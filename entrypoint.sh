#!/usr/bin/env bash
set -euo pipefail

# ── Memory pressure: who dies first ────────────────────────────────
# This box can drive the host out of RAM. When that happens something has to be
# killed — by earlyoom (below, off by default) or, as the backstop, the kernel
# OOM killer that host/unraid-memory-guard.sh arms — and both pick by
# oom_score_adj:
#
#   +1000  commands agents run (tests, linters, builds, browsers) — set in
#          /etc/zsh/zshenv for any shell started by Claude Code, Codex or agy
#    +300  everything else in this box: agent sessions, tmux, shells, Mutagen,
#          dockerd and the daemons below. Set here and inherited; sshd saves
#          this value at startup and restores it in every session it forks.
#       0  the host — Unraid itself, VMs, other containers (and containers run
#          inside this box: runc sets them to 0 explicitly)
#   -1000  sshd, PID 1 — OpenSSH applies that to itself
#
# So agent commands go first, then this box, and the host last.
echo 300 > /proc/self/oom_score_adj \
  || echo "entrypoint: could not set oom_score_adj — OOM kills will not prefer this box" >&2

# Grow /dev/shm for headless browsers. Docker's 64 MB default starves parallel
# Chromium renderers (crashes surface as "Page crashed" / "Target closed").
# The container runs --privileged, so an in-place remount is permitted; if it
# isn't (non-privileged run), keep the default and continue.
mount -o remount,size=12g /dev/shm || echo "entrypoint: /dev/shm remount skipped (needs --privileged)" >&2

# ── Client homes: /home/<user> must be persistent for any <user> ───
#
# A synced device addresses its files on this box by the absolute path it uses
# itself — Mutagen's beta root is `dev:$HOME/.superset/...`, so both ends speak
# one set of paths. That makes the whole prefix, not any single name under it,
# the thing that has to live on persistent storage. Only /home/dev, /workspace,
# /etc/ssh/keys and /run/secrets are mapped, so a plain /home/<user> directory
# sits in the container's writable layer: an Unraid rebuild discards it, every
# sync halts on root deletion, and the refill lands in docker.img (a 200 GB loop
# shared with every other container on the host) to be discarded again by the
# next update. Hence bind, not symlink — /workspace mounted over the prefix
# makes every name under it persistent without the box knowing any of them, so
# a device nobody has configured here yet works on first connect.
#
# RUNBOOK — adding a device
#   1. Append its SSH public key to the SSH_AUTHORIZED_KEYS container variable
#      (keys separated by `|`) and restart the container: authorized_keys is
#      rewritten from that variable at boot, so a key added without a restart
#      is not live yet.
#   2. Give it access to the tunnel — Cloudflare Access for the hostname, and
#      `ProxyCommand cloudflared access ssh --hostname %h` in its ssh config.
#   3. Point its syncs at `dev:$HOME/...`, the device's own home path. Create
#      nothing on the box: the first sync creates /home/<user>, which IS
#      /workspace/<user> on devkeep/workspace, and survives every rebuild.
#   There is no step 4. Two caveats worth knowing:
#   - Devices that share a username share one tree. Same person on two
#     machines, fine; two people, pick distinct usernames.
#   - A device that keeps homes outside /home and /Users (Fedora Silverblue
#     uses /var/home) needs that prefix added to CLIENT_HOME_PREFIXES in the
#     container template. Nothing else changes.
#
# dev's own home is a separate mapping (devkeep/home, a different dataset) and
# every tool here expects it at /home/dev, so it is stashed aside and re-bound
# on top once the prefixes are in place. Failure unwinds and leaves Docker's
# own /home/dev mount strictly alone: without it sshd has no authorized_keys
# and this box is unreachable through its own tunnel.
CLIENT_HOME_PREFIXES="${CLIENT_HOME_PREFIXES:-/home /Users}"
devhome_stash=/run/devbox-devhome
mirror_bound=""
stash_bound=0
devhome_bound=0

is_mount() { awk -v t="$1" '$2==t{f=1} END{exit !f}' /proc/mounts; }

mirror_unwind() {
  if [ "$devhome_bound" = 1 ]; then umount /home/dev || true; devhome_bound=0; fi
  for p in $mirror_bound; do umount "$p" || true; done
  mirror_bound=""
  if [ "$stash_bound" = 1 ]; then umount "$devhome_stash" || true; stash_bound=0; fi
  return 0
}

mirror_setup() {
  # No /home/dev mount means no mapping to preserve — and nothing persistent to
  # bind into either, so leave the layout alone rather than invent one.
  is_mount /home/dev || return 1
  mkdir -p /workspace "$devhome_stash" || return 1
  mount --bind /home/dev "$devhome_stash" || return 1
  stash_bound=1
  for p in $CLIENT_HOME_PREFIXES; do
    # Refuse to shadow a mapped path. /home/dev is stashed above and re-bound
    # below; any other mapping under a prefix (or the prefix itself) would
    # vanish behind the bind with its data still on the host and nothing
    # saying so. Leave the layout alone and name the mapping instead.
    shadowed="$(awk -v p="$p" '$2=="/home/dev"{next} $2==p || index($2, p "/")==1 {print $2; exit}' /proc/mounts)"
    if [ -n "$shadowed" ]; then
      echo "entrypoint: $shadowed is a mapped path under $p — not binding over it" >&2
      return 1
    fi
    mkdir -p "$p" || return 1
    mount --bind /workspace "$p" || return 1
    mirror_bound="$mirror_bound $p"
  done
  mkdir -p /home/dev || return 1   # now /workspace/dev, a mountpoint only
  mount --bind "$devhome_stash" /home/dev || return 1
  devhome_bound=1
  # Prove dev's home is back before the rest of the boot writes into it.
  [ "$(stat -c %d:%i /home/dev)" = "$(stat -c %d:%i "$devhome_stash")" ] || return 1
}

if mirror_setup; then
  echo "entrypoint: client homes persistent at${mirror_bound} -> /workspace" >&2
else
  mirror_unwind
  echo "entrypoint: client home prefixes not bound; falling back to per-name links (reason above — a mount refusal, or the bind needs --privileged)" >&2
  # Fallback for a non-privileged run: link the names already on /workspace.
  # Covers devices that have synced before; a new one still lands in the
  # container layer, so the warning above is the thing to act on.
  for ws in /workspace/*/; do
    name="$(basename "$ws")"
    [ -d "$ws/.superset" ] || continue
    if [ -d "/home/$name" ] && [ ! -L "/home/$name" ]; then
      echo "entrypoint: /home/$name is a real directory, not a link to $ws — leaving it alone" >&2
      continue
    fi
    ln -snf "/workspace/$name" "/home/$name" \
      || echo "entrypoint: could not link /home/$name -> /workspace/$name" >&2
  done
fi

# Grant the dev user access to the passed-through GPU so headless browsers can
# use the iGPU. The render node is world-accessible, but card0 isn't, and its
# group id is host-defined — resolve it at runtime rather than hardcoding.
# Fully best-effort: absent device or odd gids must not block boot.
if [ -e /dev/dri/renderD128 ]; then
  gpu_gid="$(stat -c %g /dev/dri/renderD128)"
  getent group "$gpu_gid" >/dev/null 2>&1 || groupadd -g "$gpu_gid" render-host || true
  gpu_group="$(getent group "$gpu_gid" | cut -d: -f1 || true)"
  [ -n "$gpu_group" ] && usermod -aG "$gpu_group" dev || true
fi

# Persistent SSH host keys (survive image rebuilds)
HOST_KEYS=/etc/ssh/keys
mkdir -p "$HOST_KEYS"
if [ ! -f "$HOST_KEYS/ssh_host_ed25519_key" ]; then
  ssh-keygen -t ed25519 -f "$HOST_KEYS/ssh_host_ed25519_key" -N ""
  ssh-keygen -t rsa -b 4096 -f "$HOST_KEYS/ssh_host_rsa_key" -N ""
fi
chmod 600 "$HOST_KEYS"/*_key
chmod 644 "$HOST_KEYS"/*.pub

# Seed /home/dev from /etc/skel-dev on every boot.
# `cp -an` is no-clobber + recursive — adds any files the image now ships
# without touching the user's existing customizations (Claude Code creds,
# shell history, atuin DB, etc).
cp -an /etc/skel-dev/. /home/dev/ 2>/dev/null || true

# Deep-merge .claude/settings.json from skel into the user's existing
# file. `cp -an` above skips files that already exist, but settings.json
# is additive — new fields the image ships still need
# to land alongside the user's prior customizations. User values win on
# overlapping keys; new skel keys fill in the gaps.
SKEL_SETTINGS=/etc/skel-dev/.claude/settings.json
USER_SETTINGS=/home/dev/.claude/settings.json
if [ -f "$SKEL_SETTINGS" ] && [ -f "$USER_SETTINGS" ]; then
  tmp=$(mktemp)
  if jq -s '.[0] * .[1]' "$SKEL_SETTINGS" "$USER_SETTINGS" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$USER_SETTINGS"
  else
    rm -f "$tmp"
  fi
fi

# Sweep retired env keys out of the user's settings.json.
#
# The merge above can only ever ADD: user values win on overlapping keys, so
# dropping a key from the image's settings leaves the old one live in
# /home/dev forever. That is not cosmetic — ANTHROPIC_BASE_URL outlived the
# headroom proxy it pointed at (127.0.0.1:8787), and with nothing listening
# there every `claude` in the box hung on its first API call with no error
# printed. A tool removed from the image has to be unconfigured here too.
#
# Add a key here when the service behind it leaves the image; drop it again
# once no live container can still be carrying it.
RETIRED_ENV_KEYS='ANTHROPIC_BASE_URL'
if [ -f "$USER_SETTINGS" ]; then
  tmp=$(mktemp)
  if jq --arg keys "$RETIRED_ENV_KEYS" \
       'if has("env") then .env |= delpaths([$keys | split(" ") | .[] | [.]]) else . end' \
       "$USER_SETTINGS" > "$tmp" 2>/dev/null; then
    cmp -s "$tmp" "$USER_SETTINGS" || echo "entrypoint: cleared retired env keys ($RETIRED_ENV_KEYS) from settings.json" >&2
    mv "$tmp" "$USER_SETTINGS"
  else
    rm -f "$tmp"
    echo "entrypoint: retired-env-key sweep failed; settings.json left as-is" >&2
  fi
fi

# authorized_keys from env var (keys separated by `|`)
mkdir -p /home/dev/.ssh
if [ -n "${SSH_AUTHORIZED_KEYS:-}" ]; then
  printf '%s' "$SSH_AUTHORIZED_KEYS" | tr '|' '\n' > /home/dev/.ssh/authorized_keys
fi
chown -R dev:dev /home/dev/.ssh
chmod 700 /home/dev/.ssh
[ -f /home/dev/.ssh/authorized_keys ] && chmod 600 /home/dev/.ssh/authorized_keys

# Mounted git SSH key (private)
if [ -f /run/secrets/git_ed25519 ]; then
  install -m 600 -o dev -g dev /run/secrets/git_ed25519 /home/dev/.ssh/id_ed25519
fi

# Timezone — forced to UTC, deliberately not configurable.
#
# A local zone stamps a recoverable offset onto every timestamp this box
# emits (git dates, log lines, generated files), which pins the operator to a
# geography. UTC is therefore a fixed part of the image's posture rather than
# a per-container preference, and an inherited `-e TZ=...` from the host's
# container config is overridden rather than honoured.
#
# The override is announced rather than applied silently: a setting that
# quietly ignores what the operator asked for is the kind of surprise that
# costs an hour to diagnose later.
if [ -n "${TZ:-}" ] && [ "$TZ" != "UTC" ]; then
  echo "entrypoint: ignoring inherited TZ=$TZ — this image pins UTC (privacy posture)" >&2
fi
export TZ=UTC
ln -snf /usr/share/zoneinfo/UTC /etc/localtime
echo UTC > /etc/timezone

# Bridge selected container env vars into SSH sessions. sshd doesn't pass its
# own environment to login shells, so vars set via `docker run -e` (Unraid
# "Variable" entries) never reach interactive shells or the tools launched from
# them (git, gh, claude). Write them to a file /etc/zsh/zshenv sources for every
# zsh invocation. Rewritten from scratch each boot so a removed var doesn't linger.
RUNTIME_ENV=/etc/zsh/env.runtime
: > "$RUNTIME_ENV"
for var in GITHUB_PERSONAL_ACCESS_TOKEN FAL_KEY KEYROUTER_TOKEN; do
  val="${!var:-}"
  [ -n "$val" ] && printf 'export %s=%q\n' "$var" "$val" >> "$RUNTIME_ENV"
done
# Map the PAT to GH_TOKEN so the `gh` CLI authenticates as the same account
# (ctf05) with no separate `gh auth login`. git authenticates via the
# github.com credential helper in /etc/gitconfig, which reads the PAT directly.
if [ -n "${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]; then
  printf 'export GH_TOKEN=%q\n' "$GITHUB_PERSONAL_ACCESS_TOKEN" >> "$RUNTIME_ENV"
fi
chown dev:dev "$RUNTIME_ENV"
chmod 600 "$RUNTIME_ENV"

# ── Backup settings: for devbox-backup only ────────────────────────
# The BACKUP_* container variables (see devbox-backup.sh) go to one root-only
# file on a tmpfs, so they never touch a disk, and the passwords are taken out
# of this script's exported environment. Everything started from here on
# (dockerd, cswap, keyrouter, Orca, sshd and so every login) inherits PID 1's
# environment, and none of it needs them. They are deliberately NOT bridged
# into env.runtime, which reaches every shell and agent.
#
# This keeps them out of environments, not out of reach: root in this box can
# still read them (this file, /proc/<pid>/environ of earlier processes, docker
# inspect on the host). That is the threat the separate rest-server answers;
# see devbox-backup.sh.
BACKUP_STATE=/run/devbox-backup
mkdir -p "$BACKUP_STATE"
if ! is_mount "$BACKUP_STATE"; then
  mount -t tmpfs -o size=1m,mode=0700 tmpfs "$BACKUP_STATE" \
    || echo "entrypoint: tmpfs for $BACKUP_STATE needs --privileged; backup settings stay in the container layer (root-only)" >&2
fi
chmod 700 "$BACKUP_STATE"
(
  umask 077
  : > "$BACKUP_STATE/env"
  for var in BACKUP_RESTIC_PASSWORD BACKUP_REST_PASSWORD BACKUP_REST_USER BACKUP_REPO BACKUP_HOST; do
    val="${!var:-}"
    # `if`, not `[ ] &&`: a false test as the subshell's last command would
    # become its exit status, and set -e would end the boot over an unset
    # optional variable.
    if [ -n "$val" ]; then printf '%s=%q\n' "$var" "$val" >> "$BACKUP_STATE/env"; fi
  done
)
export -n BACKUP_RESTIC_PASSWORD BACKUP_REST_PASSWORD

chown -R dev:dev /home/dev

# Ensure the bind-mounted /workspace is owned by `dev` so Mutagen syncs
# from the laptop can write through the SSH user. Top-level only — don't
# recurse, both to keep boot fast and to leave existing per-project trees
# alone (their content already has correct ownership from prior writes).
mkdir -p /workspace
chown dev:dev /workspace


# Start the Docker daemon so `docker` works out of the box, the same way
# it would on a normal machine. Skipped if the host's docker.sock is
# bind-mounted in (docker-out-of-docker mode) — in that case the existing
# socket is the host daemon and we shouldn't start a second one.
# Requires the container to be run with --privileged.
#
# The gate probes for a LIVE daemon, not for a socket file. A file test is
# wrong after an unclean stop: the socket inode survives in the container
# filesystem, so the gate reads "daemon present", skips startup, and leaves
# Docker dead for the whole boot with no respawn loop to recover it — the
# state that has to be fixed by hand every time. Worse, it is self-
# perpetuating: a broken stack invites whoever finds it to repair Docker by
# hand, and concurrent hand-repair of one daemon is how this box gets wedged.
# A live host socket still answers here, so docker-out-of-docker is unchanged.
if ! docker -H unix:///var/run/docker.sock info >/dev/null 2>&1; then
  # dockerd refuses to bind over a leftover socket, so a stale one must go
  # before the loop starts. Harmless when the path is already absent.
  rm -f /var/run/docker.sock
  mkdir -p /var/log /var/lib/docker

  # Respawn loop: a single dockerd crash used to wedge the container's Docker
  # for the rest of the boot. Looping in a backgrounded subshell means transient
  # failures self-heal; the 3s sleep keeps a permanently-broken daemon (e.g.
  # /var/lib/docker landed on overlay-on-overlay) from spinning hot.
  (
    while :; do
      printf '[entrypoint] starting dockerd at %s\n' "$(date -Iseconds)"
      dockerd || true
      printf '[entrypoint] dockerd exited at %s; restarting in 3s\n' "$(date -Iseconds)"
      sleep 3
    done
  ) >> /var/log/dockerd.log 2>&1 &

  # Block until the socket accepts connections so SSH sessions don't race the
  # daemon. ~30s ceiling; surface the outcome in both /var/log/dockerd.log and
  # container stderr (visible via `docker logs`) so a broken setup is obvious
  # without having to exec in and dig.
  ready=0
  for _ in $(seq 1 60); do
    if [ -S /var/run/docker.sock ] && docker -H unix:///var/run/docker.sock info >/dev/null 2>&1; then
      ready=1; break
    fi
    sleep 0.5
  done
  if [ "$ready" = 1 ]; then
    printf '[entrypoint] dockerd ready at %s\n' "$(date -Iseconds)" >> /var/log/dockerd.log
  else
    printf '[entrypoint] WARNING: dockerd did not come up within 30s\n' >> /var/log/dockerd.log
    echo "entrypoint: dockerd did not come up within 30s — see /var/log/dockerd.log" >&2
  fi
fi

# ── claude-swap: rotate Claude Code across accounts before limits ──
# On by default. Disable per-container with CSWAP_ENABLED=0 (also accepts
# false/no/off). Accounts are added once by hand (`/login` in claude, then
# `cswap add`) and persist under /home/dev/.local/share/claude-swap.
#
# Policy is re-asserted every boot so the container env is the single source of
# truth — `cswap config set` by hand is overwritten on restart, the same way an
# inherited TZ is. It is written to cswap's settings.json rather than passed as
# flags so the dashboard and manual `cswap switch` see the same policy:
#   CSWAP_THRESHOLD  switch when the active account's binding 5h/7d window
#                    reaches this pct (default 99; many parallel sessions can
#                    use up the last 1% between ~60s usage polls, so lower it
#                    if they hit the limit before the switch)
#   CSWAP_STRATEGY   weekly-first (default) stays on the active account until
#                    the threshold, then moves to the one whose weekly window
#                    resets soonest; consume-first makes that move below the
#                    threshold too; best picks the most headroom
#   CSWAP_MODEL      optional per-model weekly limits to fold in (e.g. Opus)
#
# Don't also enable auto-switch inside the cswap dashboard: the state lock keeps
# two engines from corrupting anything, but they double the polling against
# the per-account usage-endpoint budget.
CSWAP_THRESHOLD="${CSWAP_THRESHOLD:-99}"
CSWAP_STRATEGY="${CSWAP_STRATEGY:-weekly-first}"
case "${CSWAP_ENABLED:-1}" in
  0|false|False|FALSE|no|No|NO|off|Off|OFF) cswap_on=0 ;;
  *) cswap_on=1 ;;
esac

cswap_dev() {
  runuser -u dev -- env HOME=/home/dev PATH=/usr/local/bin:/usr/bin:/bin cswap "$@"
}

if [ "$cswap_on" = 1 ]; then
  touch /var/log/cswap.log && chown dev:dev /var/log/cswap.log || true

  {
    cswap_dev config set autoswitch.threshold "$CSWAP_THRESHOLD" \
      && cswap_dev config set autoswitch.strategy "$CSWAP_STRATEGY" \
      && if [ -n "${CSWAP_MODEL:-}" ]; then
           cswap_dev config set autoswitch.model "$CSWAP_MODEL"
         else
           cswap_dev config unset autoswitch.model
         fi
  } >> /var/log/cswap.log 2>&1 \
    || echo "entrypoint: cswap config failed — auto-switch runs on prior settings; see /var/log/cswap.log" >&2

  # Engine under a respawn loop, run as dev. With no accounts added yet it
  # idles (polling, logging no-active-account) rather than exiting, so it
  # starts switching on its own once accounts exist. The 60s restart delay
  # (vs 3s for dockerd) keeps a persistently failing engine from
  # flooding the log; SIGTERM is handled by cswap itself.
  (
    while :; do
      printf '[entrypoint] starting cswap auto at %s (threshold %s%%, %s)\n' \
        "$(date -Iseconds)" "$CSWAP_THRESHOLD" "$CSWAP_STRATEGY"
      cswap_dev auto --json || true
      printf '[entrypoint] cswap auto exited at %s; restarting in 60s\n' "$(date -Iseconds)"
      sleep 60
    done
  ) >> /var/log/cswap.log 2>&1 &
else
  echo "entrypoint: claude-swap auto-switch disabled (CSWAP_ENABLED=${CSWAP_ENABLED:-})" >&2
fi

# ── keyrouter: one API endpoint over several Anthropic org keys ────
# Starts only when at least one KEYROUTER_KEY_<n> is set (Unraid "Variable"
# entries, one per Max plan's Console org). Apps reach it with
# ANTHROPIC_BASE_URL=$KEYROUTER_URL and ANTHROPIC_API_KEY=$KEYROUTER_TOKEN.
#
# The real keys reach only this process: they are deliberately NOT bridged into
# env.runtime, and neither is ANTHROPIC_BASE_URL or ANTHROPIC_API_KEY — an
# exported ANTHROPIC_API_KEY makes Claude Code bill the API instead of the
# subscription, and the plan credits don't cover Claude Code anyway. Only the
# client token and the URL reach shells. With KEYROUTER_TOKEN set the proxy
# listens on all interfaces (so containers started inside this box can reach it
# at the docker0 gateway); without one it stays on loopback.
KEYROUTER_PORT="${KEYROUTER_PORT:-4000}"
if compgen -e | grep -qE '^KEYROUTER_KEY_[0-9]+$'; then
  touch /var/log/keyrouter.log && chown dev:dev /var/log/keyrouter.log || true
  printf 'export KEYROUTER_URL=%q\n' "http://127.0.0.1:${KEYROUTER_PORT}" >> "$RUNTIME_ENV"

  (
    while :; do
      runuser -u dev -- env HOME=/home/dev PATH=/usr/local/bin:/usr/bin:/bin \
        KEYROUTER_PORT="$KEYROUTER_PORT" keyrouter || true
      printf '[entrypoint] keyrouter exited at %s; restarting in 3s\n' "$(date -Iseconds)"
      sleep 3
    done
  ) >> /var/log/keyrouter.log 2>&1 &
fi

# ── devbox-backup: restic every 10 minutes, as the laptop does ─────
# On by default; BACKUP_ENABLED=0 (also false/no/off) disables it. The schedule
# starts even before BACKUP_* is set and says so in its log every 10 minutes
# instead of exiting, so the first backup comes from a restart after the
# variables are added, with nothing else to switch on.
#
# Root, because the backup covers sshd's host keys and files of every uid.
# `env -i` for the same reason as Orca below: PID 1's environment holds the
# KEYROUTER_KEY_* org keys and every other container variable, and restic needs
# none of them. devbox-backup reads its own settings from /run/devbox-backup.
# The 60s restart delay keeps a broken script from flooding the log.
case "${BACKUP_ENABLED:-1}" in
  0|false|False|FALSE|no|No|NO|off|Off|OFF) backup_on=0 ;;
  *) backup_on=1 ;;
esac

if [ "$backup_on" = 1 ]; then
  touch /var/log/devbox-backup.log && chmod 644 /var/log/devbox-backup.log || true
  (
    while :; do
      printf '[entrypoint] starting devbox-backup loop at %s\n' "$(date -Iseconds)"
      env -i HOME=/root USER=root LOGNAME=root LANG=C.UTF-8 LC_ALL=C.UTF-8 TZ=UTC \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        devbox-backup loop || true
      printf '[entrypoint] devbox-backup loop exited at %s; restarting in 60s\n' "$(date -Iseconds)"
      sleep 60
    done
  ) >> /var/log/devbox-backup.log 2>&1 &
else
  echo "entrypoint: devbox-backup disabled (BACKUP_ENABLED=${BACKUP_ENABLED:-})" >&2
fi

# ── Orca: the host Orca Mobile pairs with, through Orca Relay ──────
# The Orca desktop app on a virtual display, so the phone reaches the agents on
# this box through Orca Relay — outbound only, no open port, laptop closed or
# not. orca-relay.sh says why it is the desktop app and not `orca-ide serve`,
# and what the keyring is for. On by default; ORCA_ENABLED=0 (also
# false/no/off) disables it. tmux is untouched either way.
#
# One Orca runtime per box. A laptop whose Orca still uses this box as an SSH
# host starts a second one (~/.orca-remote/orcad) over the same ~/.orca; connect
# that laptop as a Remote Orca Server instead. `orca-relay status` warns while
# both are up.
#
# `env -i`, unlike the runuser calls above: runuser keeps PID 1's environment,
# and that holds KEYROUTER_KEY_* — the real org keys, which must reach only
# keyrouter — plus every other container variable. Everything Orca starts
# (terminals, agents, `gh`) would inherit them. orca-relay sources env.runtime
# itself, the same bridge SSH logins get. The 10s restart delay gives a
# crashed Orca's helpers time to exit; its PTY daemon is meant to stay, and
# keeps terminals alive across the restart.
case "${ORCA_ENABLED:-1}" in
  0|false|False|FALSE|no|No|NO|off|Off|OFF) orca_on=0 ;;
  *) orca_on=1 ;;
esac

if [ "$orca_on" = 1 ] && [ -x /opt/Orca/orca-ide ]; then
  touch /var/log/orca.log && chown dev:dev /var/log/orca.log || true
  (
    while :; do
      printf '[entrypoint] starting orca-relay at %s\n' "$(date -Iseconds)"
      runuser -u dev -- env -i HOME=/home/dev USER=dev LOGNAME=dev \
        LANG=C.UTF-8 LC_ALL=C.UTF-8 PATH=/usr/local/bin:/usr/bin:/bin \
        orca-relay run || true
      printf '[entrypoint] orca-relay exited at %s; restarting in 10s\n' "$(date -Iseconds)"
      sleep 10
    done
  ) >> /var/log/orca.log 2>&1 &
elif [ "$orca_on" = 1 ]; then
  echo "entrypoint: Orca is not installed in this image (/opt/Orca/orca-ide); Orca Relay not started" >&2
else
  echo "entrypoint: Orca disabled (ORCA_ENABLED=${ORCA_ENABLED:-})" >&2
fi

# ── earlyoom: end the agent command, not the session ──────────────
# Kills before the host runs short, and only what agents ran. Off by default —
# the binary stays installed; EARLYOOM_ENABLED=1 (also true/yes/on) turns it on.
# While it is off, the kernel OOM killer armed by host/unraid-memory-guard.sh is
# the only thing that kills, still preferring agent commands via oom_score_adj.
#
# /proc/meminfo here is the host's, so the thresholds are host-wide: SIGTERM at
# 1 GiB available, SIGKILL at 512 MiB — about 0.8% of a 128 GiB host, so nearly
# everything is usable first. `-s 100` takes swap out of the decision: zram
# lives in RAM and already shows up as lost MemAvailable, so it gets used to the
# full before anything dies. The process namespace means only this box's
# processes are ever candidates; the host's are invisible from here.
#
# The victim is the highest oom_score, i.e. the largest process of an agent
# command (+1000, see the top of this file) — a browser, a test worker — and
# the next-largest after that, one at a time, until memory recovers. --ignore
# makes sessions and infrastructure untouchable outright; if they are all that
# is left, earlyoom does nothing and the kernel's OOM killer is the backstop.
# Orca counts as both: every Orca process is named orca-ide, the PTY daemon its
# terminals hang off included. Names are matched as the kernel truncates them,
# to 15 characters (dbus-run-sessio, gnome-keyring-d). The backup schedule
# (devbox-backup, and the timeout around each run) is protected; restic itself
# deliberately is not: under real pressure a backup should die before a Claude
# session does, and the next run 10 minutes later picks up where it left off.
#
# No -g (kill the victim's whole process group), deliberately: --ignore only
# stops a process being chosen, not being in the chosen one's group, and
# Claude Code starts MCP servers in its own group — so one oversized MCP server
# would take its session down with it.
case "${EARLYOOM_ENABLED:-0}" in
  1|true|True|TRUE|yes|Yes|YES|on|On|ON) earlyoom_on=1 ;;
  *) earlyoom_on=0 ;;
esac

if [ "$earlyoom_on" = 1 ]; then
  (
    while :; do
      printf '[entrypoint] starting earlyoom at %s\n' "$(date -Iseconds)"
      earlyoom -M 1048576,524288 -s 100,100 -p -r 3600 \
        --ignore '^(sshd|sshd-session|tmux.*|zsh|bash|claude|mutagen-agent|ttyguard|dockerd|containerd.*|runc|docker-proxy|runuser|sleep|cswap|keyrouter|earlyoom|orca-ide|orca-relay|Xvfb|dbus-daemon|dbus-run-sessio|gnome-keyring-d|devbox-backup|timeout)$' \
        || true
      printf '[entrypoint] earlyoom exited at %s; restarting in 3s\n' "$(date -Iseconds)"
      sleep 3
    done
  ) >> /var/log/earlyoom.log 2>&1 &
else
  echo "entrypoint: earlyoom disabled (EARLYOOM_ENABLED=${EARLYOOM_ENABLED:-})" >&2
fi

exec /usr/sbin/sshd -D -e
