#!/usr/bin/env bash
# scripts/ops/maintenance.sh — the host's one weekly maintenance window.
#
# Runs by maintenance.timer on Monday at midnight (local wall clock, so CET in
# winter and CEST in summer with no DST edit): package index refresh, upgrade, the
# cleanups that follow an upgrade, the distro jobs whose own timers are masked by
# `make install-config` (log rotation, the dpkg database backup, the man-page
# index, tmpfiles aging, the weekly TRIM + ext4 scrub), and one fail2ban whitelist
# pass. Everything that used to be a separate unit happens here, in one serialized
# window, so nothing fights the same apt lock or the same disk at midnight.
#
# The merged jobs are CALLED, not reimplemented (`systemctl start <unit>.service`):
# the distro's own unit keeps its configuration and its failure reporting, and a
# timer that is masked cannot drift away from the logic that used to run under it.
#
# The window ends by rebooting the host — the week's single restart — and only
# when every step above exited 0. A failed step exits non-zero first, so the reboot
# is skipped and systemd records the failure (`systemctl --failed`); a host
# upgraded but not restarted waits for the next window.
#
# Kopia snapshots and the local-branch prune are NOT here: they belong to
# kefocloud-nightly.sh / kefocloud.timer, because they depend on the kopia
# module and on GitHub credentials and must skip quietly when those are absent.
# A snapshot failure therefore cannot block this window's reboot — it never
# reaches the failure count below, and it must not be folded into it.
# This script is the opposite: a maintenance step that fails must be visible, so
# it exits non-zero and systemd records it.
#
# The one reclamation it deliberately never does is one that could destroy
# something still in use (`docker system prune -a`, volume prune, `--purge` of
# anything beyond orphaned packages).
#
# Plan mode: `DRYRUN=1 bash scripts/ops/maintenance.sh`.
set -uo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)"
. "$ROOT/scripts/lib/instance.sh" 2>/dev/null || true
. "$ROOT/scripts/lib/dryrun.sh"

LOCK="${DATA_DIR:-$ROOT/data}/.nightly.lock"
# A serialized window, not a race: kefocloud.timer holds this while a snapshot
# uploads over the tailnet, and starting an upgrade on the same disk mid-upload
# is exactly what the lock exists to prevent. Twice the longest snapshot budget.
LOCK_WAIT=7200

say() { printf 'maintenance: %s\n' "$*"; }
step() { printf '\n== %s ==\n' "$*"; }
# start_unit <unit> — run a distro job that lost its timer to this window.
start_unit() {
  local u="$1"
  if ! systemctl cat "$u" >/dev/null 2>&1; then
    say "$u is absent on this host — skipped"; return 0
  fi
  if [ "${DRY:-0}" = 1 ]; then dryrun_plan "systemctl start $u"; return 0; fi
  run "systemctl start $u" systemctl start "$u"
}
fail=0
run() {   # run <description> <command...>
  local d="$1"; shift
  if [ "${DRY:-0}" = 1 ]; then dryrun_plan "$d"; return 0; fi
  if ! timeout "${STEP_BUDGET:-3600}" "$@"; then
    say "FAILED: $d"
    fail=$((fail + 1))
  fi
}

dryrun_wanted "$@" && DRY=1
dryrun_args "$@"

if [ "${DRY:-0}" != 1 ]; then
  [ -d "${DATA_DIR:-$ROOT/data}" ] || { say "${DATA_DIR:-$ROOT/data} is missing — no instance to maintain"; exit 1; }
  exec 9>"$LOCK" || { say "cannot open $LOCK"; exit 1; }
  if ! flock -w "$LOCK_WAIT" 9; then
    say "still waiting on $LOCK after ${LOCK_WAIT}s (a snapshot is running) — this window is skipped"
    exit 1
  fi
fi

# 1. Package index and upgrade. --force-confold keeps a locally edited config
#    instead of prompting: nothing here may stop on a question.
step "packages: update + full upgrade"
# apt's download helper drops to APT::Sandbox::User and mkstemps there; when the
# host's /tmp is not writable by that user every index is discarded with a `W:`
# line and apt still exits 0, so the night upgrades from yesterday's lists. A
# private temp dir owned by the sandbox user leaves /tmp's mode alone.
apt_env=(env DEBIAN_FRONTEND=noninteractive)
apt_tmp=
if [ "${DRY:-0}" != 1 ]; then
  apt_tmp=$(mktemp -d /var/tmp/kefocloud-apt.XXXXXX) || apt_tmp=
  if [ -n "$apt_tmp" ]; then
    apt_user=$(apt-config dump 2>/dev/null | sed -n 's/^APT::Sandbox::User "\(.*\)";/\1/p')
    [ -n "$apt_user" ] && chown "$apt_user" "$apt_tmp" 2>/dev/null
    trap 'rm -rf "$apt_tmp"' EXIT
    apt_env+=(TMPDIR="$apt_tmp")
  fi
fi
run "apt-get update" "${apt_env[@]}" \
    apt-get -y -o Dpkg::Options::=--force-confold update
run "apt-get full-upgrade" "${apt_env[@]}" \
    apt-get -y -o Dpkg::Options::=--force-confold full-upgrade
if [ -e /var/run/reboot-required ] && [ "${DRY:-0}" != 1 ]; then
  say "$(cat /var/run/reboot-required 2>/dev/null || echo 'a reboot is required') — recorded; this window restarts the host at the end"
fi

# 2. What the upgrade left behind.
step "packages: autoremove + clean"
run "apt-get autoremove --purge" env DEBIAN_FRONTEND=noninteractive \
    apt-get -y autoremove --purge
run "apt-get clean" apt-get clean

# 3. The distro jobs whose timers are masked so this window owns them. Order
#    matters only in that these follow the upgrade: log rotation and the dpkg
#    database copy should describe the packages that are now installed.
step "merged: tmpfiles, logrotate, dpkg database backup, man-page index"
run "systemd-tmpfiles --clean" systemd-tmpfiles --clean
start_unit logrotate.service
start_unit dpkg-db-backup.service
start_unit man-db.service

# 4. Docker. The upgrade often lands a new docker-ce, and dockerd then restarts
#    and recreates /var/run/docker.sock. Containers that bind that socket keep the
#    OLD inode — live-restore is exactly why they are still running — so every
#    docker-API call inside them fails with `connect ECONNREFUSED
#    /var/run/docker.sock`. That is how Kuma reported the whole stack down while
#    every site still answered 200, and it stayed wrong until someone restarted
#    the container by hand. Restart only the socket clients that predate the
#    socket, so a normal night touches nothing.
socket_clients() {
  local sock=/var/run/docker.sock sock_at id started name
  [ -S "$sock" ] || { say "$sock is absent — no socket clients to refresh"; return 0; }
  sock_at=$(stat -c %Y "$sock" 2>/dev/null) || return 0
  for id in $(docker ps -q 2>/dev/null); do
    case "$(docker inspect -f '{{range .HostConfig.Binds}}{{.}} {{end}}' "$id" 2>/dev/null)" in
      *"$sock"*) ;;
      *) continue ;;
    esac
    started=$(docker inspect -f '{{.State.StartedAt}}' "$id" 2>/dev/null) || continue
    [ "$(date -d "$started" +%s 2>/dev/null || echo 0)" -lt "$sock_at" ] || continue
    name=$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##')
    run "docker restart $name (holds a socket from before dockerd restarted)" \
        docker restart "$id"
  done
}
#    Container garbage: dangling images and build cache only, `-a` would drop
#    images the compose files still name, and a re-pull needs the network.
if command -v docker >/dev/null 2>&1; then
  step "docker: socket clients, dangling images + build cache"
  socket_clients
  run "docker image prune" docker image prune -f
  run "docker builder prune (all build cache)" docker builder prune -f
else
  say "docker is absent — no container cleanup"
fi

# 5. Journal. Nothing is kept past this window: rotate, then vacuum everything, so
#    the next week starts from the reboot with no history carried across windows.
#    Project logs under LOG_DIR stay logrotate's business.
if command -v journalctl >/dev/null 2>&1; then
  step "journal: rotate, then keep nothing"
  run "journalctl --rotate" journalctl --rotate
  run "journalctl --vacuum-time=1s" journalctl --vacuum-time=1s --quiet
fi

# 6. Weekly: TRIM and the ext4 scrub, which were weekly timers of their own. The
#    window itself is weekly now, so they run in every window — no ISO-day test.
step "weekly: TRIM + ext4 scrub"
start_unit fstrim.service
start_unit e2scrub_all.service

# 7. One fail2ban whitelist pass after the upgrade: a restart can leave a ban
#    behind, and the per-minute repair loop is the steady state, not this.
if [ -x "$ROOT/scripts/ops/fail2ban-tailnet-sync.sh" ]; then
  step "fail2ban: tailnet whitelist + unban pass"
  run "fail2ban tailnet sync" "$ROOT/scripts/ops/fail2ban-tailnet-sync.sh"
fi

[ "${DRY:-0}" = 1 ] && dryrun_end "the window above would run"

if [ "$fail" -ne 0 ]; then
  say "$fail step(s) failed — see the lines above and 'journalctl -u maintenance'; nothing reboots"
  exit 1
fi
say "window complete"

# 8. Reboot. The window owns the host's single restart, and it only happens once
#    every step above exited 0 and the host has been up for a day. The 24h floor is
#    what keeps a Persistent=true catch-up run (a host that was off on Monday, so
#    the window runs at boot) from restarting a host that just came up.
uptime_s=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)
if [ "${uptime_s:-0}" -lt 86400 ]; then
  say "nothing reboots: uptime is ${uptime_s}s, under a day — a catch-up window, not the Monday one"
  exit 0
fi
say "rebooting"
sync
systemctl --no-block reboot
