#!/usr/bin/env bash
#
# scripts/image-updater-selftest.sh — drive scripts/image-updater.sh with a
# fake registry, fake docker and fake hooks. No root, no network, no Docker.
#
#     ./scripts/image-updater-selftest.sh
#
# Covers: --check, patch pinning, no-op runs, idle deferral (once/day), pull
# failure (nothing changed), verify failure -> rollback + hold, hold expiry and
# hold clearing on a newer tag, rollback failure -> FAILED, --to override and
# tag validation, interrupted-update recovery, manual hold and --status.
#
set -uo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/image-updater-selftest.XXXXXX" 2>/dev/null) || {
  echo "cannot create a temp dir (set TMPDIR to a writable location)" >&2
  exit 1
}
trap 'rm -rf "$TMP"' EXIT

export CONF_DIR=$TMP/etc
export STATE_ROOT=$TMP/state
export BACKUP_ROOT=$TMP/backups
export RUN_DIR=$TMP/run
mkdir -p "$CONF_DIR" "$TMP/proj" "$TMP/hooks"

# shellcheck source=scripts/image-updater.sh
. "$REPO/scripts/image-updater.sh"

# ── assertions ───────────────────────────────────────────────────────────────

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$*"; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (expected '$2', got '$3')"; fi; }
contains() { if grep -q -- "$2" "$3" 2>/dev/null; then ok "$1"; else no "$1 (missing '$2' in $3)"; fi; }
lacks() { if grep -q -- "$2" "$3" 2>/dev/null; then no "$1 (unexpected '$2' in $3)"; else ok "$1"; fi; }
count() { if [ -f "$1" ]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }
sval() { sed -n "s/^$1=//p" "$STATE_ROOT/demo/state" 2>/dev/null; }
tval() { sed -n "s/^$1=//p" "$TMP/image.env" 2>/dev/null; }

# ── fake world ───────────────────────────────────────────────────────────────

DOCKER_LOG=$TMP/docker.log
NOTIFY_LOG=$TMP/notify.log
T_EPOCH=1800000000
FAIL_UP_AT=0

now() { echo "$T_EPOCH"; }
notify() { printf '%s | %s | %s\n' "$1" "$2" "$4" >>"$NOTIFY_LOG"; }
registry_tags() { cat "$TMP/tags.json"; }

docker() {
  printf '%s\n' "$*" >>"$DOCKER_LOG"
  case $1 in
    pull)
      [ -f "$TMP/pull_fail" ] && return 1
      if [ "$2" = "$IMAGE_REPO:latest" ]; then cp "$TMP/remote_latest_id" "$TMP/latest_id"; fi
      return 0
      ;;
    image)
      cat "$TMP/latest_id" 2>/dev/null || echo "id-old"
      return 0
      ;;
    inspect)
      case ${3:-} in
        *State.Health*) cat "$TMP/health" 2>/dev/null || echo running ;;
        *Config.Image*) cat "$TMP/container_image" 2>/dev/null || echo "" ;;
        *) echo "" ;;
      esac
      return 0
      ;;
    compose)
      shift
      while [ $# -gt 0 ]; do
        case $1 in
          --project-directory | -f | --env-file) shift 2 ;;
          *) break ;;
        esac
      done
      local sub=$1
      shift
      case $sub in
        pull)
          [ -f "$TMP/pull_fail" ] && return 1
          return 0
          ;;
        stop) return 0 ;;
        up)
          [ -f "$TMP/up_fail" ] && return 1
          local n tag
          n=$(cat "$TMP/up_count" 2>/dev/null || echo 0)
          n=$((n + 1))
          echo "$n" >"$TMP/up_count"
          tag=$(read_current_tag)
          printf '%s:%s\n' "$IMAGE_REPO" "$tag" >"$TMP/container_image"
          if [ "$FAIL_UP_AT" = "$n" ]; then echo unhealthy >"$TMP/health"; else echo healthy >"$TMP/health"; fi
          return 0
          ;;
      esac
      ;;
  esac
  return 0
}

write_hooks() {
  cat >"$TMP/hooks/idle" <<EOF
#!/usr/bin/env bash
[ -f "$TMP/busy" ] && exit 1
exit 0
EOF
  cat >"$TMP/hooks/backup" <<EOF
#!/usr/bin/env bash
mkdir -p "\$1"; echo data >"\$1/db"; [ -f "$TMP/backup_fail" ] && exit 1; echo "\$1"
EOF
  cat >"$TMP/hooks/restore" <<EOF
#!/usr/bin/env bash
[ -f "$TMP/restore_fail" ] && exit 1
echo "\$1" >"$TMP/restored"
exit 0
EOF
  cat >"$TMP/hooks/verify" <<EOF
#!/usr/bin/env bash
[ -f "$TMP/verify_fail" ] && exit 1
exit 0
EOF
  chmod +x "$TMP/hooks/"*
}

write_config() { # policy [overrides...]
  local policy=${1:-patch}
  cat >"$CONF_DIR/demo.env" <<EOF
APP=demo
PROJECT_DIR=$TMP/proj
COMPOSE_FILE=$TMP/proj/compose.yaml
SERVICE=demo
CONTAINER=demo
IMAGE_REPO=ghcr.io/example/demo
POLICY=$policy
ALLOW_PRERELEASE=false
TAG_SOURCE=env
TAG_FILE=$TMP/image.env
TAG_VARIABLE=IMAGE_TAG
WAIT_TIMEOUT=5
VERIFY_RETRIES=1
VERIFY_DELAY=0
BACKUP_KEEP=2
HOLD_AFTER=${HOLD_AFTER_TEST:-24h}
IDLE_HOOK=$TMP/hooks/idle
BACKUP_HOOK=$TMP/hooks/backup
RESTORE_HOOK=$TMP/hooks/restore
VERIFY_HOOK=$TMP/hooks/verify
NTFY_ENV_FILE=$TMP/notify.env
EOF
}

reset_world() {
  rm -rf "$STATE_ROOT" "$BACKUP_ROOT" "$RUN_DIR" "$CONF_DIR"
  rm -f "$TMP/busy" "$TMP/restored" "$TMP/pull_fail" "$TMP/verify_fail" \
    "$TMP/restore_fail" "$TMP/up_fail" "$TMP/backup_fail" "$TMP/up_count" \
    "$TMP/health" "$TMP/container_image" "$TMP/tags.json" "$TMP/image.env" \
    "$TMP/notify.env" "$TMP/latest_id" "$TMP/remote_latest_id"
  mkdir -p "$CONF_DIR" "$TMP/hooks" "$TMP/proj"
  : >"$DOCKER_LOG"
  : >"$NOTIFY_LOG"
  T_EPOCH=1800000000
  FAIL_UP_AT=0
  HOLD_AFTER_TEST=24h
  printf 'NTFY_TOPIC=test-topic\nNTFY_URL=https://ntfy.example\n' >"$TMP/notify.env"
  printf 'IMAGE_REPO=ghcr.io/example/demo\nIMAGE_TAG=2.2.5\n' >"$TMP/image.env"
  printf '{"name":"demo","tags":["2.2.5","2.2.6","2.2.7","2.6.0","2.6.7","latest"]}\n' >"$TMP/tags.json"
  printf 'ghcr.io/example/demo:2.2.5\n' >"$TMP/container_image"
  printf 'healthy\n' >"$TMP/health"
  printf 'id-a\n' >"$TMP/latest_id"
  printf 'id-a\n' >"$TMP/remote_latest_id"
  write_hooks
  write_config patch
}

run() { main demo "$@"; EC=$?; }

# ── 1. --check changes nothing ──────────────────────────────────────────────

printf '\n== --check\n'
reset_world
run --check >"$TMP/check.out" 2>&1
is "check exits 0" 0 "$EC"
contains "check reports current" 'current=2.2.5' "$TMP/check.out"
contains "check reports patch target" 'target=2.2.7' "$TMP/check.out"
contains "check reports update available" 'update=yes' "$TMP/check.out"
contains "check reports the newer minor" 'newer_outside_policy=2.6.7' "$TMP/check.out"
is "check wrote no state" 0 "$(count "$TMP/docker.log")"
is "check left the tag alone" 2.2.5 "$(tval IMAGE_TAG)"
[ -d "$STATE_ROOT/demo" ] && no "check created a state dir" || ok "check created no state dir"

# ── 2. patch update applies, second run is a no-op ──────────────────────────

printf '\n== patch update\n'
reset_world
run >"$TMP/run.out" 2>&1
is "update exits 0" 0 "$EC"
is "phase DONE" DONE "$(sval PHASE)"
is "tag moved to 2.2.7" 2.2.7 "$(tval IMAGE_TAG)"
is "tag file keeps other keys" ghcr.io/example/demo "$(tval IMAGE_REPO)"
is "container runs the new image" ghcr.io/example/demo:2.2.7 "$(cat "$TMP/container_image")"
contains "compose pull called" 'compose .* pull' "$DOCKER_LOG"
contains "compose up called" 'compose .* up -d --wait' "$DOCKER_LOG"
contains "success notified old -> new" 'updated 2.2.5 -> 2.2.7' "$NOTIFY_LOG"
n=$(count "$DOCKER_LOG")
run >"$TMP/run2.out" 2>&1
is "second run exits 0" 0 "$EC"
is "second run is a no-op" "$n" "$(count "$DOCKER_LOG")"
contains "second run reports up to date" 'already at 2.2.7' "$TMP/run2.out"
contains "second run reports the newer minor once" '2.6.7 available' "$NOTIFY_LOG"
is "second run notifications: update + newer minor" 2 "$(count "$NOTIFY_LOG")"
run >/dev/null 2>&1
is "third run does not repeat the newer-minor notice" 2 "$(count "$NOTIFY_LOG")"

# ── 3. idle deferral, notify once a day ─────────────────────────────────────

printf '\n== idle deferral\n'
reset_world
: >"$TMP/busy"
run >"$TMP/defer1.out" 2>&1
is "deferred run exits 0" 0 "$EC"
is "phase DEFERRED" DEFERRED "$(sval PHASE)"
is "tag untouched while busy" 2.2.5 "$(tval IMAGE_TAG)"
lacks "no pull while busy" 'pull' "$DOCKER_LOG"
contains "deferral notified once" 'deferred' "$NOTIFY_LOG"
is "one deferral notification" 1 "$(count "$NOTIFY_LOG")"
T_EPOCH=$((T_EPOCH + 60))
run >/dev/null 2>&1
is "same-day deferral does not re-notify" 1 "$(count "$NOTIFY_LOG")"
T_EPOCH=$((T_EPOCH + 86400))
run >/dev/null 2>&1
is "next-day deferral notifies again" 2 "$(count "$NOTIFY_LOG")"

# ── 4. pull failure changes nothing ─────────────────────────────────────────

printf '\n== pull failure\n'
reset_world
: >"$TMP/pull_fail"
run >"$TMP/pull.out" 2>&1
is "pull failure exits 1" 1 "$EC"
is "tag unchanged after failed pull" 2.2.5 "$(tval IMAGE_TAG)"
is "container still on the old image" ghcr.io/example/demo:2.2.5 "$(cat "$TMP/container_image")"
is "state says pull failed" 'pull failed; nothing changed' "$(sval RESULT)"
lacks "no compose up after failed pull" 'up -d' "$DOCKER_LOG"
is "backup kept for inspection" 1 "$([ -d "$BACKUP_ROOT/demo" ] && echo 1 || echo 0)"

# ── 5. verify failure -> rollback + hold + newer tag clears hold ────────────

printf '\n== verify failure -> rollback\n'
reset_world
FAIL_UP_AT=1
run >"$TMP/rb.out" 2>&1
is "rollback path exits 1" 1 "$EC"
is "phase ROLLED_BACK" ROLLED_BACK "$(sval PHASE)"
is "tag rolled back" 2.2.5 "$(tval IMAGE_TAG)"
is "restore hook ran" 1 "$([ -f "$TMP/restored" ] && echo 1 || echo 0)"
contains "rollback notified" 'Rolled back to 2.2.5' "$NOTIFY_LOG"
is "auto-hold recorded for the failed tag" 2.2.7 "$(sval HOLD_TAG)"
is "hold window is in the future" 1 "$([ "$(sval HOLD_UNTIL)" -gt "$T_EPOCH" ] && echo 1 || echo 0)"

n=$(count "$DOCKER_LOG")
T_EPOCH=$((T_EPOCH + 600))
run >"$TMP/held.out" 2>&1
is "held same-tag run exits 0" 0 "$EC"
is "held run makes no docker calls" "$n" "$(count "$DOCKER_LOG")"

FAIL_UP_AT=0
printf '{"name":"demo","tags":["2.2.5","2.2.7","2.2.8","2.6.7","latest"]}\n' >"$TMP/tags.json"
T_EPOCH=$((T_EPOCH + 60))
run >"$TMP/newer.out" 2>&1
is "newer tag clears the hold" 0 "$EC"
is "newer patch applied" 2.2.8 "$(tval IMAGE_TAG)"
is "phase DONE after newer patch" DONE "$(sval PHASE)"
is "hold cleared on success" 0 "$(sval HOLD_UNTIL)"

# ── 6. rollback failure -> FAILED + urgent, no retry loop ───────────────────

printf '\n== rollback failure\n'
reset_world
FAIL_UP_AT=1
: >"$TMP/restore_fail"
run >"$TMP/rbfail.out" 2>&1
is "failed rollback exits 1" 1 "$EC"
is "phase FAILED" FAILED "$(sval PHASE)"
contains "urgent FAILED notification" 'updater FAILED demo' "$NOTIFY_LOG"
n=$(count "$DOCKER_LOG")
run >/dev/null 2>&1
is "FAILED run does not retry immediately" "$n" "$(count "$DOCKER_LOG")"

# ── 7. --to bypasses policy; invalid tags are rejected before any write ─────

printf '\n== --to override\n'
reset_world
write_config pin
run >"$TMP/pin.out" 2>&1
is "pin policy is a no-op" 2.2.5 "$(tval IMAGE_TAG)"
contains "pin check reports no update" 'already at 2.2.5' "$TMP/pin.out"

run --to 2.6.7 >"$TMP/to.out" 2>&1
is "--to applies across minors" 0 "$EC"
is "--to target deployed" 2.6.7 "$(tval IMAGE_TAG)"
is "--to phase DONE" DONE "$(sval PHASE)"

for bad in 2.6 latest '2.6.7-rc1' 'evil;rm -rf /' ''; do
  reset_world
  ( main demo --to "$bad" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] || is "--to '$bad' rejected as config error" 2 "$rc"
  is "--to '$bad' left the tag alone" 2.2.5 "$(tval IMAGE_TAG)"
  is "--to '$bad' made no docker calls" 0 "$(count "$DOCKER_LOG")"
done

# ── 8. interrupted update recovery ──────────────────────────────────────────

printf '\n== interrupted update recovery\n'
reset_world
mkdir -p "$STATE_ROOT/demo" "$BACKUP_ROOT/demo/old"
printf 'old' >"$BACKUP_ROOT/demo/old/db"
cat >"$STATE_ROOT/demo/state" <<EOF
PHASE=SWITCHED
TARGET_TAG=2.2.7
PREV_TAG=2.2.5
BACKUP_PATH=$BACKUP_ROOT/demo/old
RESULT=
HOLD_UNTIL=0
HOLD_TAG=
LAST_DEFER_NOTIFY=0
LAST_RUN=0
LAST_OK=
EOF
printf 'IMAGE_TAG=2.2.7\n' >>"$TMP/image.env"
printf 'ghcr.io/example/demo:2.2.7\n' >"$TMP/container_image"
run >"$TMP/rec1.out" 2>&1
is "completed update is recovered as DONE" DONE "$(sval PHASE)"
contains "recovery notified" 'recovered' "$NOTIFY_LOG"
is "no rollback when the update had landed" 0 "$([ -f "$TMP/restored" ] && echo 1 || echo 0)"

reset_world
mkdir -p "$STATE_ROOT/demo" "$BACKUP_ROOT/demo/old"
printf 'old' >"$BACKUP_ROOT/demo/old/db"
cat >"$STATE_ROOT/demo/state" <<EOF
PHASE=PULLED
TARGET_TAG=2.2.7
PREV_TAG=2.2.5
BACKUP_PATH=$BACKUP_ROOT/demo/old
RESULT=
HOLD_UNTIL=0
HOLD_TAG=
LAST_DEFER_NOTIFY=0
LAST_RUN=0
LAST_OK=
EOF
run >"$TMP/rec2.out" 2>&1
is "unfinished update is rolled back" ROLLED_BACK "$(sval PHASE)"
is "tag restored after interrupted update" 2.2.5 "$(tval IMAGE_TAG)"
is "restore hook ran for recovery" 1 "$([ -f "$TMP/restored" ] && echo 1 || echo 0)"

# ── 9. manual hold and --status ─────────────────────────────────────────────

printf '\n== manual hold + status\n'
reset_world
run --hold on >/dev/null 2>&1
is "hold on creates the flag" 1 "$([ -e "$CONF_DIR/demo.hold" ] && echo 1 || echo 0)"
run >"$TMP/hold.out" 2>&1
is "manual hold exits 0" 0 "$EC"
is "manual hold blocks docker work" 0 "$(count "$DOCKER_LOG")"
contains "manual hold message" 'manual hold present' "$TMP/hold.out"
run --hold off >/dev/null 2>&1
is "hold off removes the flag" 0 "$([ -e "$CONF_DIR/demo.hold" ] && echo 1 || echo 0)"
run --status >"$TMP/status.out" 2>&1
contains "status prints phase" 'phase=' "$TMP/status.out"
contains "status prints current tag" 'current=2.2.5' "$TMP/status.out"

# ── 10. policy=latest compares image IDs ────────────────────────────────────

printf '\n== policy latest\n'
reset_world
write_config latest
printf 'IMAGE_REPO=ghcr.io/example/demo\nIMAGE_TAG=latest\n' >"$TMP/image.env"
printf 'ghcr.io/example/demo:latest\n' >"$TMP/container_image"
run >"$TMP/lat1.out" 2>&1
is "latest with unchanged id is a no-op" 0 "$EC"
contains "latest no-op reported" 'nothing to do' "$TMP/lat1.out"
lacks "latest no-op does not recreate" 'up -d' "$DOCKER_LOG"
printf 'id-b\n' >"$TMP/remote_latest_id"
run >"$TMP/lat2.out" 2>&1
is "latest with a new id updates" 0 "$EC"
is "latest update phase DONE" DONE "$(sval PHASE)"
contains "latest pulled before backup" 'pull ghcr.io/example/demo:latest' "$DOCKER_LOG"
contains "latest notified" 'updated latest -> latest' "$NOTIFY_LOG"

# ── 11. newer minor/major notification ──────────────────────────────────────

printf '\n== newer minor/major notification\n'
reset_world
write_config patch
printf 'IMAGE_REPO=ghcr.io/example/demo\nIMAGE_TAG=2.6.7\n' >"$TMP/image.env"
printf 'ghcr.io/example/demo:2.6.7\n' >"$TMP/container_image"
printf '{"tags":["2.6.7","3.0.0"]}\n' >"$TMP/tags.json"
run >"$TMP/nm1.out" 2>&1
is "no same-minor patch: stays put" 2.6.7 "$(tval IMAGE_TAG)"
contains "newer major notified" '3.0.0 available' "$NOTIFY_LOG"
is "newer tag recorded in state" 3.0.0 "$(sval NEWER_TAG)"
n=$(count "$NOTIFY_LOG")
run >/dev/null 2>&1
is "same newer tag not notified twice" "$n" "$(count "$NOTIFY_LOG")"
printf '{"tags":["2.6.7","3.1.0"]}\n' >"$TMP/tags.json"
run >/dev/null 2>&1
is "a newer tag notifies again" $((n + 1)) "$(count "$NOTIFY_LOG")"

# ── summary ──────────────────────────────────────────────────────────────────

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
