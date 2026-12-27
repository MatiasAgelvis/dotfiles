#!/usr/bin/env bash
#
# scripts/image-updater.sh — pinned-image updater engine.
#
# Design: docs/updater.md
#
#   image-updater <app>                  # one timed run (policy + hold apply)
#   image-updater <app> --check          # resolve target, change nothing
#   image-updater <app> --status         # print state / last result
#   image-updater <app> --to <tag>       # explicit one-off target (bypasses policy)
#   image-updater <app> --hold on|off    # manual hold: no automatic updates
#
# Config:  /etc/image-updater/<app>.env      (root 0600, declarative values)
# State:   /var/lib/image-updater/<app>/state (root 0600)
# Backups: /var/backups/image-updater/<app>/  (root 0700)
# Lock:    /run/image-updater/<app>.lock
# Notify:  NTFY_ENV_FILE (default /etc/homelab-health/env)
#
# Exit: 0 ok / no update / deferred / held, 1 update failed or rolled back,
#       2 configuration error.
#
set -uo pipefail

CONF_DIR=${CONF_DIR:-/etc/image-updater}
STATE_ROOT=${STATE_ROOT:-/var/lib/image-updater}
BACKUP_ROOT=${BACKUP_ROOT:-/var/backups/image-updater}
RUN_DIR=${RUN_DIR:-/run/image-updater}
DEFAULT_NTFY_ENV=/etc/homelab-health/env

# ── generic helpers ──────────────────────────────────────────────────────────

now() { date +%s; }
is_uint() { case ${1:-} in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
have() { command -v "$1" >/dev/null 2>&1; }
# BSD/macOS has no `timeout`; every bounded external command goes through
# this. Never wrap a shell function (timeout execs a real binary).
run_timeout() { # seconds cmd...
  local t=$1
  shift
  if have timeout && [ "$(type -t "$1" 2>/dev/null)" != function ]; then
    timeout "$t" "$@"
  else
    "$@"
  fi
}

log() { printf 'image-updater: %s\n' "$*" >&2; }
die() { printf 'image-updater: %s\n' "$*" >&2; exit "${2:-2}"; }

file_owner() { stat -c %u "$1" 2>/dev/null || stat -f %u "$1" 2>/dev/null || echo -1; }
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || echo '?'; }

parse_duration() { # 90 | 90s | 15m | 24h | 7d -> seconds
  local v=${1:-} n u
  case $v in
    '' | *[!0-9smhd]*) return 1 ;;
  esac
  u=${v#"${v%?}"}
  case $u in
    [0-9]) printf '%s' "$v"; return 0 ;;
  esac
  n=${v%?}
  is_uint "$n" || return 1
  case $u in
    s) printf '%s' "$n" ;;
    m) printf '%s' "$((n * 60))" ;;
    h) printf '%s' "$((n * 3600))" ;;
    d) printf '%s' "$((n * 86400))" ;;
    *) return 1 ;;
  esac
}

# Allowlisted KEY=VALUE parser: a config file can never execute anything.
parse_env_file() {
  local file=$1 allowed=" $2 " line key val
  [ -r "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in '' | \#*) continue ;; esac
    case $line in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    val=${line#*=}
    key=$(printf '%s' "$key" | tr -d '[:space:]')
    case $allowed in *" $key "*) ;; *) continue ;; esac
    val=$(printf '%s' "$val" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    case $val in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    printf -v "$key" '%s' "$val"
  done <"$file"
}

# ── configuration ────────────────────────────────────────────────────────────

CONFIG_KEYS="APP PROJECT_DIR COMPOSE_FILE SERVICE CONTAINER IMAGE_REPO POLICY \
ALLOW_PRERELEASE TAG_SOURCE TAG_FILE TAG_VARIABLE WAIT_TIMEOUT VERIFY_RETRIES \
VERIFY_DELAY BACKUP_KEEP HOLD_AFTER BACKUP_DIR ADAPTER_DIR NTFY_ENV_FILE \
IDLE_HOOK BACKUP_HOOK RESTORE_HOOK VERIFY_HOOK DATA_DIR DATA_UID APP_ENV_FILE"

load_config() { # app
  local app=$1
  APP=$app
  PROJECT_DIR=${PROJECT_DIR:-}
  COMPOSE_FILE=${COMPOSE_FILE:-}
  SERVICE=${SERVICE:-}
  CONTAINER=${CONTAINER:-}
  IMAGE_REPO=${IMAGE_REPO:-}
  POLICY=${POLICY:-}
  ALLOW_PRERELEASE=${ALLOW_PRERELEASE:-}
  TAG_SOURCE=${TAG_SOURCE:-env}
  TAG_FILE=${TAG_FILE:-}
  TAG_VARIABLE=${TAG_VARIABLE:-IMAGE_TAG}
  WAIT_TIMEOUT=${WAIT_TIMEOUT:-}
  VERIFY_RETRIES=${VERIFY_RETRIES:-}
  VERIFY_DELAY=${VERIFY_DELAY:-}
  BACKUP_KEEP=${BACKUP_KEEP:-}
  HOLD_AFTER=${HOLD_AFTER:-}
  BACKUP_DIR=${BACKUP_DIR:-}
  ADAPTER_DIR=${ADAPTER_DIR:-}
  NTFY_ENV_FILE=${NTFY_ENV_FILE:-}
  IDLE_HOOK=${IDLE_HOOK:-}
  BACKUP_HOOK=${BACKUP_HOOK:-}
  RESTORE_HOOK=${RESTORE_HOOK:-}
  VERIFY_HOOK=${VERIFY_HOOK:-}
  DATA_DIR=${DATA_DIR:-}
  DATA_UID=${DATA_UID:-}
  APP_ENV_FILE=${APP_ENV_FILE:-}

  parse_env_file "$CONF_DIR/$app.env" "$CONFIG_KEYS"

  [ -n "$PROJECT_DIR" ] || PROJECT_DIR=$(dirname "$COMPOSE_FILE")
  [ -n "$BACKUP_DIR" ] || BACKUP_DIR="$BACKUP_ROOT/$app"
  WAIT_TIMEOUT=${WAIT_TIMEOUT:-90}
  VERIFY_RETRIES=${VERIFY_RETRIES:-3}
  VERIFY_DELAY=${VERIFY_DELAY:-5}
  BACKUP_KEEP=${BACKUP_KEEP:-5}
  HOLD_AFTER=${HOLD_AFTER:-24h}
  NTFY_ENV_FILE=${NTFY_ENV_FILE:-$DEFAULT_NTFY_ENV}
  DATA_UID=${DATA_UID:-1000}
  ALLOW_PRERELEASE=${ALLOW_PRERELEASE:-false}

  STATE_DIR=$STATE_ROOT/$app
  STATE_FILE=$STATE_DIR/state
  HOLD_FILE=$CONF_DIR/$app.hold
  LOCK_FILE=$RUN_DIR/$app.lock
}

config_error() { printf 'image-updater: configuration error: %s\n' "$*" >&2; exit 2; }

require_executable() { # path
  [ -x "$1" ] || config_error "$2 is not executable: $1"
}

validate_config() { # [need_write=1]
  local need_write=${1:-0}
  [ "$APP" = "$(basename "$APP")" ] || config_error "invalid APP name '$APP'"
  case $POLICY in pin | patch | latest) ;; *)
    config_error "POLICY must be pin|patch|latest (got '$POLICY')" ;;
  esac
  case $ALLOW_PRERELEASE in true | false) ;; *)
    config_error "ALLOW_PRERELEASE must be true|false (got '$ALLOW_PRERELEASE')" ;;
  esac
  case $TAG_SOURCE in env) ;; *)
    config_error "TAG_SOURCE must be env (got '$TAG_SOURCE')" ;;
  esac
  [ -n "$COMPOSE_FILE" ] || config_error "COMPOSE_FILE is required"
  [ -n "$SERVICE" ] || config_error "SERVICE is required"
  [ -n "$CONTAINER" ] || config_error "CONTAINER is required"
  [ -n "$IMAGE_REPO" ] || config_error "IMAGE_REPO is required"
  case $IMAGE_REPO in
    *:* | *' '*) config_error "IMAGE_REPO must not contain a tag or spaces" ;;
  esac
  case $IMAGE_REPO in
    */*) ;;
    *) config_error "IMAGE_REPO must look like registry/owner/name" ;;
  esac
  [ -n "$TAG_FILE" ] || config_error "TAG_FILE is required"
  [ -r "$TAG_FILE" ] || config_error "TAG_FILE is not readable: $TAG_FILE"
  if [ "$need_write" = 1 ]; then
    [ -w "$TAG_FILE" ] || config_error "TAG_FILE is not writable: $TAG_FILE"
  fi
  is_uint "$WAIT_TIMEOUT" || config_error "WAIT_TIMEOUT must be an integer"
  is_uint "$VERIFY_RETRIES" || config_error "VERIFY_RETRIES must be an integer"
  is_uint "$VERIFY_DELAY" || config_error "VERIFY_DELAY must be an integer"
  is_uint "$BACKUP_KEEP" || config_error "BACKUP_KEEP must be an integer"
  parse_duration "$HOLD_AFTER" >/dev/null || config_error "HOLD_AFTER must be a duration like 24h"
  local hook
  for hook in IDLE_HOOK BACKUP_HOOK RESTORE_HOOK VERIFY_HOOK; do
    local p=${!hook:-}
    [ -n "$p" ] || continue
    require_executable "$p" "$hook"
    if [ "$(id -u)" = 0 ] && [ "$(file_owner "$p")" != 0 ]; then
      config_error "$hook is not root-owned: $p"
    fi
  done
  case $TAG_VARIABLE in
    '' | *[!A-Za-z0-9_]*) config_error "invalid TAG_VARIABLE '$TAG_VARIABLE'" ;;
  esac
}

# ── notify ───────────────────────────────────────────────────────────────────

notify() { # title priority tags body
  local title=$1 prio=$2 tags=$3 body=$4 topic url click
  NTFY_TOPIC="" NTFY_URL="" CLICK_URL=""
  parse_env_file "$NTFY_ENV_FILE" "NTFY_TOPIC NTFY_URL CLICK_URL"
  topic=${NTFY_TOPIC:-}
  url=${NTFY_URL:-https://ntfy.sh}
  click=${CLICK_URL:-}
  [ -n "$topic" ] || return 0
  have curl || return 0
  curl -s -o /dev/null --max-time 10 \
    -H "Title: $title" -H "Priority: $prio" -H "Tags: $tags" \
    -H "Click: $click" -d "$body" "$url/$topic" >/dev/null 2>&1 || true
}

# ── persistent state ─────────────────────────────────────────────────────────

state_reset() {
  ST_PHASE=IDLE ST_TARGET_TAG="" ST_PREV_TAG="" ST_BACKUP_PATH=""
  ST_RESULT="" ST_HOLD_UNTIL=0 ST_HOLD_TAG="" ST_LAST_DEFER_NOTIFY=0
  ST_NEWER_TAG=""
  ST_LAST_RUN=0 ST_LAST_OK=""
}

state_load() {
  [ -r "$STATE_FILE" ] || return 0
  local key val
  while IFS='=' read -r key val; do
    case $key in
      PHASE) ST_PHASE=$val ;;
      TARGET_TAG) ST_TARGET_TAG=$val ;;
      PREV_TAG) ST_PREV_TAG=$val ;;
      BACKUP_PATH) ST_BACKUP_PATH=$val ;;
      RESULT) ST_RESULT=$val ;;
      HOLD_UNTIL) ST_HOLD_UNTIL=${val:-0} ;;
      HOLD_TAG) ST_HOLD_TAG=$val ;;
      LAST_DEFER_NOTIFY) ST_LAST_DEFER_NOTIFY=${val:-0} ;;
      NEWER_TAG) ST_NEWER_TAG=$val ;;
      LAST_RUN) ST_LAST_RUN=${val:-0} ;;
      LAST_OK) ST_LAST_OK=$val ;;
    esac
  done <"$STATE_FILE"
}

state_save() {
  local tmp
  mkdir -p "$STATE_DIR" 2>/dev/null || return 1
  tmp="$STATE_FILE.tmp.$$"
  {
    printf 'PHASE=%s\n' "$ST_PHASE"
    printf 'TARGET_TAG=%s\n' "$ST_TARGET_TAG"
    printf 'PREV_TAG=%s\n' "$ST_PREV_TAG"
    printf 'BACKUP_PATH=%s\n' "$ST_BACKUP_PATH"
    printf 'RESULT=%s\n' "$ST_RESULT"
    printf 'HOLD_UNTIL=%s\n' "$ST_HOLD_UNTIL"
    printf 'HOLD_TAG=%s\n' "$ST_HOLD_TAG"
    printf 'LAST_DEFER_NOTIFY=%s\n' "$ST_LAST_DEFER_NOTIFY"
    printf 'NEWER_TAG=%s\n' "$ST_NEWER_TAG"
    printf 'LAST_RUN=%s\n' "$ST_LAST_RUN"
    printf 'LAST_OK=%s\n' "$ST_LAST_OK"
  } >"$tmp" || return 1
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$STATE_FILE"
}

# ── tag env file ─────────────────────────────────────────────────────────────

read_current_tag() {
  local line
  [ -r "$TAG_FILE" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in
      "$TAG_VARIABLE"=*)
        printf '%s' "${line#*=}"
        return 0
        ;;
    esac
  done <"$TAG_FILE"
  return 1
}

write_current_tag() { # new_tag
  local new=$1 tmp line wrote=0
  tmp=$(mktemp "${TAG_FILE}.XXXXXX") || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in
      "$TAG_VARIABLE"=*)
        printf '%s=%s\n' "$TAG_VARIABLE" "$new" >>"$tmp"
        wrote=1
        ;;
      *) printf '%s\n' "$line" >>"$tmp" ;;
    esac
  done <"$TAG_FILE"
  if [ "$wrote" = 0 ]; then printf '%s=%s\n' "$TAG_VARIABLE" "$new" >>"$tmp"; fi
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$TAG_FILE"
}

# ── registry + version logic ─────────────────────────────────────────────────

# Prints the raw tags/list JSON for a repo. Only HTTPS; ghcr.io and Docker Hub.
registry_tags() { # repo
  local repo=$1 host path token
  host=${repo%%/*}
  path=${repo#*/}
  case $host in
    ghcr.io)
      token=$(curl -fsS --max-time 15 \
        "https://ghcr.io/token?scope=repository:${path}:pull&service=ghcr.io" 2>/dev/null |
        sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
      [ -n "$token" ] || return 1
      curl -fsS --max-time 20 -H "Authorization: Bearer $token" \
        "https://ghcr.io/v2/${path}/tags/list?n=1000" 2>/dev/null
      ;;
    docker.io | registry-1.docker.io | index.docker.io)
      # Docker Hub: official images (one path component) live under library/
      case $path in */*) ;; *) path="library/$path" ;; esac
      token=$(curl -fsS --max-time 15 \
        "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${path}:pull" 2>/dev/null |
        sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
      [ -n "$token" ] || return 1
      curl -fsS --max-time 20 -H "Authorization: Bearer $token" \
        "https://registry-1.docker.io/v2/${path}/tags/list?n=1000" 2>/dev/null
      ;;
    *) return 1 ;;
  esac
}

tag_is_stable() { case ${1:-} in *[!0-9.]* | '' | .* | *. | *..*) return 1 ;; esac
  [[ ${1:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
tag_is_pre() { [[ ${1:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9A-Za-z.-]+$ ]]; }
tag_allowed() {
  tag_is_stable "$1" && return 0
  [ "$ALLOW_PRERELEASE" = true ] && tag_is_pre "$1"
}

tag_key() { # -> zero-padded sortable key (prerelease sorts below release)
  local t=$1 base core pre=0
  base=${t%%-*}
  IFS=. read -r a b c <<<"$base"
  case $t in *-*) pre=1 ;; esac
  printf '%010d%010d%010d%d' "${a:-0}" "${b:-0}" "${c:-0}" "$((1 - pre))"
}

# Prints the set of allowed tags from registry JSON, one per line.
list_tags() { # repo
  local repo=$1 json t
  json=$(registry_tags "$repo") || return 1
  # Trailing newline matters: `while read` skips a final line without one,
  # and command substitution strips the newline the registry sent.
  printf '%s\n' "$json" | tr ',' '\n' | sed -n 's/.*"\([0-9][^"]*\)".*/\1/p' |
    while IFS= read -r t; do
      tag_allowed "$t" && printf '%s\n' "$t"
    done
}

# Resolve the target tag for the policy. Prints nothing and returns 1 on error.
resolve_target() { # current_tag
  local current=$1 base cmaj cmin t k best="" bestkey curkey
  case $POLICY in
    pin) printf '%s' "$current" ;;
    latest) printf 'latest' ;;
    patch)
      tag_allowed "$current" || {
        log "current tag '$current' is not a version tag; policy=patch cannot compare"
        return 1
      }
      base=${current%%-*}
      IFS=. read -r cmaj cmin _ <<<"$base"
      curkey=$(tag_key "$current")
      local tags
      tags=$(list_tags "$IMAGE_REPO") || return 1
      for t in $tags; do
        case $t in
          "$cmaj.$cmin".*) ;;
          *) continue ;;
        esac
        k=$(tag_key "$t")
        if [ "$k" \> "$bestkey" ] && [ "$k" \> "$curkey" ]; then
          best=$t
          bestkey=$k
        fi
      done
      printf '%s' "${best:-$current}"
      ;;
  esac
}

# Highest allowed tag outside the current minor (for --check information only).
newer_available() { # current_tag
  local current=$1 base cmaj cmin tags t k best="" bestkey=""
  base=${current%%-*}
  IFS=. read -r cmaj cmin _ <<<"$base"
  tags=$(list_tags "$IMAGE_REPO" 2>/dev/null) || return 1
  for t in $tags; do
    case $t in "$cmaj.$cmin".*) continue ;; esac
    k=$(tag_key "$t")
    if [ "$k" \> "$bestkey" ]; then best=$t bestkey=$k; fi
  done
  [ -n "$best" ] && printf '%s' "$best"
}

# policy=patch never applies a minor/major; report a newly seen one once per tag
# so the nightly run tells the operator (design: "a newer minor/major is
# notified, never applied"). Only called on runs with nothing to apply.
notify_newer_minor() { # current_tag
  local current=$1 newer
  [ "$POLICY" = patch ] || return 0
  newer=$(newer_available "$current" || true)
  [ -n "$newer" ] || return 0
  [ "$newer" = "${ST_NEWER_TAG:-}" ] && return 0
  ST_NEWER_TAG=$newer
  log "newer minor/major available: $newer (not applied under policy=patch)"
  notify "ubuntu: updater $APP $newer available" default "new" \
    "$APP: $newer is available upstream; policy=patch applies patches in the current minor only. Apply manually with: image-updater $APP --to $newer"
}

# ── compose / docker helpers ─────────────────────────────────────────────────

compose() {
  # A stalled registry or daemon must not hang the run. timeout(1) cannot wrap
  # a shell function, so only apply it when `docker` is a real binary.
  local limit=$((WAIT_TIMEOUT + 120))
  local -a args
  case ${1:-} in
    pull) limit=900 ;;
    stop) limit=120 ;;
  esac
  args=(compose)
  [ -n "${PROJECT_DIR:-}" ] && args+=(--project-directory "$PROJECT_DIR")
  args+=(-f "$COMPOSE_FILE")
  [ -n "${TAG_FILE:-}" ] && args+=(--env-file "$TAG_FILE")
  args+=("$@")
  if have timeout && [ "$(type -t docker 2>/dev/null)" != function ]; then
    timeout "$limit" docker "${args[@]}"
  else
    docker "${args[@]}"
  fi
}

image_id() { docker image inspect --format '{{.Id}}' "$1" 2>/dev/null; }

verify_healthy() { # expected_tag -> 0/1 (container state + image tag)
  local expected=$1 state image
  state=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$CONTAINER" 2>/dev/null) || return 1
  case $state in healthy | running) ;; *) return 1 ;; esac
  image=$(docker inspect -f '{{.Config.Image}}' "$CONTAINER" 2>/dev/null) || return 1
  case $image in *":$expected") ;; *) return 1 ;; esac
  return 0
}

verify_target() { # expected_tag
  local expected=$1 i=0
  while :; do
    if verify_healthy "$expected"; then
      if [ -z "$VERIFY_HOOK" ] || run_hook "$VERIFY_HOOK" "$expected"; then return 0; fi
    fi
    i=$((i + 1))
    [ "$i" -ge "$VERIFY_RETRIES" ] && return 1
    [ "$VERIFY_DELAY" -gt 0 ] && sleep "$VERIFY_DELAY"
  done
}

# ── hooks ────────────────────────────────────────────────────────────────────

idle_ok() {
  [ -n "$IDLE_HOOK" ] || return 0
  run_hook "$IDLE_HOOK" >/dev/null 2>&1
}

# Hooks get the app's non-secret facts in the environment; credentials live in
# the root-only APP_ENV_FILE, which the hook reads itself.
run_hook() { # hook_path args...
  local h=$1
  shift
  APP_ENV_FILE=${APP_ENV_FILE:-} DATA_DIR=${DATA_DIR:-} DATA_UID=${DATA_UID:-} \
  PROJECT_DIR=${PROJECT_DIR:-} COMPOSE_FILE=${COMPOSE_FILE:-} \
  CONTAINER=${CONTAINER:-} IMAGE_REPO=${IMAGE_REPO:-} "$h" "$@"
}

do_backup() { # -> prints backup path
  local dest ts out
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  dest="$BACKUP_DIR/$ts"
  mkdir -p "$dest" 2>/dev/null || return 1
  chmod 700 "$dest" 2>/dev/null || true
  if [ -n "$BACKUP_HOOK" ]; then
    out=$(run_hook "$BACKUP_HOOK" "$dest") || return 1
    out=$(printf '%s\n' "$out" | awk 'NF' | tail -n 1)
  elif [ -n "$DATA_DIR" ]; then
    tar -czf "$dest/data.tar.gz" -C "$DATA_DIR" . 2>/dev/null &&
      tar -tzf "$dest/data.tar.gz" >/dev/null 2>&1 || return 1
    out="$dest/data.tar.gz"
  else
    log "no BACKUP_HOOK and no DATA_DIR: refusing to update without a backup"
    return 1
  fi
  [ -n "$out" ] && [ -e "$out" ] || return 1
  chmod -R go-rwx "$dest" 2>/dev/null || true
  printf '%s' "$out"
}

do_restore() { # backup_path
  local path=$1 target
  if [ -n "$RESTORE_HOOK" ]; then
    run_hook "$RESTORE_HOOK" "$path"
    return $?
  fi
  case $path in
    *.tar.gz)
      [ -n "$DATA_DIR" ] || { log "no RESTORE_HOOK and no DATA_DIR"; return 1; }
      mkdir -p "$DATA_DIR" &&
        find "$DATA_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + &&
        tar -xzf "$path" -C "$DATA_DIR"
      return $?
      ;;
    *)
      log "no RESTORE_HOOK and backup is not a tar.gz: cannot restore $path"
      return 1
      ;;
  esac
}

prune_backups() {
  local list n=0 d
  list=$(ls -1dt "$BACKUP_DIR"/* 2>/dev/null || true)
  for d in $list; do
    n=$((n + 1))
    if [ "$n" -gt "$BACKUP_KEEP" ]; then
      log "prune: removing old backup $d"
      rm -rf -- "$d"
    fi
  done
  return 0
}

# ── update flow ──────────────────────────────────────────────────────────────

rollback() { # reason
  local reason=$1
  ST_PHASE=ROLLING_BACK
  ST_RESULT="rollback: $reason"
  state_save
  log "rollback: $reason (returning to $ST_PREV_TAG)"
  log "rollback: stopping $SERVICE"
  compose stop "$SERVICE" >/dev/null 2>&1 || true
  log "rollback: restoring backup $ST_BACKUP_PATH"
  if ! do_restore "$ST_BACKUP_PATH"; then
    ST_PHASE=FAILED
    ST_RESULT="restore failed while rolling back: $reason"
    state_save
    notify "ubuntu: updater FAILED $APP" urgent "rotating_light" \
      "$APP: restore failed while rolling back from $ST_TARGET_TAG to $ST_PREV_TAG ($reason). Manual intervention needed."
    return 1
  fi
  log "rollback: restoring $TAG_VARIABLE=$ST_PREV_TAG in $TAG_FILE"
  if ! write_current_tag "$ST_PREV_TAG"; then
    log "rollback: could not restore tag file to $ST_PREV_TAG"
  fi
  log "rollback: recreating $SERVICE"
  # compose has its own --wait-timeout for `up`; the unit's TimeoutStartSec
  # bounds the whole run. (timeout(1) cannot wrap a shell function.)
  compose up -d --wait --wait-timeout "$WAIT_TIMEOUT" "$SERVICE" >/dev/null 2>&1 || true
  log "rollback: verifying $ST_PREV_TAG"
  if verify_target "$ST_PREV_TAG"; then
    ST_PHASE=ROLLED_BACK
    ST_RESULT="rolled back to $ST_PREV_TAG ($reason)"
    ST_HOLD_UNTIL=$(($(now) + $(parse_duration "$HOLD_AFTER")))
    ST_HOLD_TAG=$ST_TARGET_TAG
    state_save
    log "rollback: ok; auto-hold $ST_TARGET_TAG for $HOLD_AFTER"
    notify "ubuntu: updater rolled back $APP" high "warning" \
      "$APP: update to $ST_TARGET_TAG failed ($reason). Rolled back to $ST_PREV_TAG. Auto-updates held until a newer tag or manual clear; backup: $ST_BACKUP_PATH"
    return 1
  fi
  ST_PHASE=FAILED
  ST_RESULT="rollback failed; app may be down ($reason)"
  state_save
  notify "ubuntu: updater FAILED $APP" urgent "rotating_light" \
    "$APP: update to $ST_TARGET_TAG failed and rollback to $ST_PREV_TAG also failed ($reason). Backup: $ST_BACKUP_PATH. Manual recovery needed."
  return 1
}

# Finish or undo an update that was interrupted mid-flight.
recover_incomplete() {
  case $ST_PHASE in
    BACKED_UP | PULLED | SWITCHED) ;;
    *) return 0 ;;
  esac
  log "state phase $ST_PHASE is incomplete; checking whether the update landed"
  if [ -n "$ST_TARGET_TAG" ] && verify_target "$ST_TARGET_TAG"; then
    ST_PHASE=DONE
    ST_RESULT="recovered: update to $ST_TARGET_TAG had completed"
    state_save
    notify "ubuntu: updater recovered $APP" default "white_check_mark" \
      "$APP: interrupted update to $ST_TARGET_TAG was already serving; marked done."
    return 0
  fi
  rollback "interrupted update recovered on next run"
  return 1
}

cmd_run() { # [target_override]
  local override=${1:-} rc
  mkdir -p "$RUN_DIR" 2>/dev/null || true
  if have flock; then
    exec 9>"$RUN_DIR/$APP_NAME.lock" || die "cannot open lock $RUN_DIR/$APP_NAME.lock"
    if ! flock -n 9; then
      log "another run holds $RUN_DIR/$APP_NAME.lock; exiting"
      exec 9>&-
      return 0
    fi
    cmd_run_locked "$override"
    rc=$?
    exec 9>&-
    return $rc
  fi
  cmd_run_locked "$override"
}

cmd_run_locked() { # [target_override]
  local override=${1:-}
  local current target before_id after_id target_pulled=0 start_ts

  load_config "$APP_NAME"
  validate_config 1
  [ -z "$override" ] || tag_allowed "$override" ||
    die "tag '$override' is not allowed for $IMAGE_REPO (strict version tag required)"

  if [ -z "$override" ] && [ -e "$HOLD_FILE" ]; then
    echo "$APP: manual hold present ($HOLD_FILE); no automatic update"
    return 0
  fi

  state_reset
  state_load
  local e
  e=$(now)

  if ! recover_incomplete; then
    return 1
  fi

  current=$(read_current_tag) || die "cannot read $TAG_VARIABLE from $TAG_FILE"

  if [ -n "$override" ]; then
    target=$override
  else
    target=$(resolve_target "$current") || die "could not resolve a target tag" 1
  fi
  log "$APP: policy=$POLICY current=$current target=$target"

  # Auto-hold after a failed update: same tag stays held; a newer tag clears it.
  if [ -z "$override" ]; then
    if [ "$ST_HOLD_UNTIL" -gt "$e" ]; then
      if [ "$ST_HOLD_TAG" = "$target" ]; then
        log "target $target is held until $(date -u -r "$ST_HOLD_UNTIL" 2>/dev/null || date -u -d "@$ST_HOLD_UNTIL" 2>/dev/null) ($ST_RESULT)"
        return 0
      fi
      log "new target $target differs from held $ST_HOLD_TAG; clearing auto-hold"
      ST_HOLD_UNTIL=0 ST_HOLD_TAG=""
    fi
  fi

  # For policy=latest the target is a moving tag: pull it first and compare IDs.
  if [ "$target" = latest ] && [ -z "$override" ]; then
    log "latest: pulling $IMAGE_REPO:latest to compare image ids"
    before_id=$(image_id "$IMAGE_REPO:latest")
    if ! run_timeout 300 docker pull "$IMAGE_REPO:latest" >/dev/null 2>&1; then
      log "pull of $IMAGE_REPO:latest failed; nothing changed"
      ST_LAST_RUN=$e
      ST_RESULT="pull failed (latest)"
      state_save
      return 1
    fi
    after_id=$(image_id "$IMAGE_REPO:latest")
    target_pulled=1
    if [ -n "$before_id" ] && [ "$before_id" = "$after_id" ] &&
      [ "$current" = latest ] && verify_healthy latest; then
      log "already running the current latest image; nothing to do"
      ST_LAST_RUN=$e
      ST_LAST_OK=$e
      ST_RESULT="up to date (latest)"
      ST_PHASE=DONE
      state_save
      return 0
    fi
  fi

  if [ "$target" = "$current" ] && [ "$target" != latest ]; then
    notify_newer_minor "$current"
    log "already at $current; nothing to do"
    ST_LAST_RUN=$e
    ST_LAST_OK=$e
    ST_RESULT="up to date ($current)"
    ST_PHASE=IDLE
    state_save
    return 0
  fi

  if ! idle_ok; then
    ST_PHASE=DEFERRED
    ST_RESULT="deferred: app busy"
    ST_LAST_RUN=$e
    if [ $((e - ST_LAST_DEFER_NOTIFY)) -ge 86400 ]; then
      ST_LAST_DEFER_NOTIFY=$e
      notify "ubuntu: updater deferred $APP" low "hourglass" \
        "$APP: update $current -> $target deferred, app is busy. Will retry next run."
    fi
    state_save
    log "idle: busy; deferred"
    return 0
  fi
  log "idle: ok"

  start_ts=$(now)
  log "updating $current -> $target"

  # 1. backup while the app still serves
  log "backup: running ${BACKUP_HOOK:-generic tar of $DATA_DIR}"
  ST_BACKUP_PATH=$(do_backup) || {
    ST_RESULT="backup failed; nothing changed"
    ST_LAST_RUN=$e
    ST_PHASE=IDLE
    state_save
    notify "ubuntu: updater backup failed $APP" high "warning" \
      "$APP: pre-update backup failed; update $current -> $target not attempted."
    return 1
  }
  log "backup: $ST_BACKUP_PATH"
  ST_PREV_TAG=$current
  ST_TARGET_TAG=$target
  ST_PHASE=BACKED_UP
  state_save

  # 2. pull (no downtime)
  if [ "$target_pulled" = 0 ]; then
    log "pull: $IMAGE_REPO:$target (service $SERVICE)"
    if ! compose pull "$SERVICE" >/dev/null 2>&1; then
      ST_RESULT="pull failed; nothing changed"
      ST_LAST_RUN=$e
      ST_PHASE=IDLE
      state_save
      log "pull: failed; tag left at $current"
      return 1
    fi
    log "pull: ok"
  else
    log "pull: already pulled latest"
  fi
  ST_PHASE=PULLED
  state_save

  # 3. switch the tag atomically, then recreate only this service
  log "switch: $TAG_VARIABLE=$target in $TAG_FILE"
  if ! write_current_tag "$target"; then
    ST_RESULT="could not write tag file; nothing changed"
    ST_LAST_RUN=$e
    ST_PHASE=IDLE
    state_save
    log "switch: failed to write $TAG_FILE"
    return 1
  fi
  ST_PHASE=SWITCHED
  state_save
  log "recreate: compose up -d --wait --wait-timeout ${WAIT_TIMEOUT}s $SERVICE"
  if ! compose up -d --wait --wait-timeout "$WAIT_TIMEOUT" "$SERVICE" >/dev/null 2>&1; then
    log "recreate: compose up did not complete cleanly"
  fi

  # 4. verify
  log "verify: health + image tag + verify hook against $target"
  if verify_target "$target"; then
    ST_PHASE=DONE
    ST_RESULT="updated $current -> $target"
    ST_LAST_OK=$(now)
    ST_LAST_RUN=$e
    ST_HOLD_UNTIL=0 ST_HOLD_TAG=""
    state_save
    prune_backups
    notify "ubuntu: updater $APP $current -> $target" default "arrow_up" \
      "$APP updated $current -> $target in $((ST_LAST_OK - start_ts))s. Backup: $ST_BACKUP_PATH"
    log "update ok: $current -> $target ($((ST_LAST_OK - start_ts))s)"
    return 0
  fi

  rollback "verify failed for $target"
  ST_LAST_RUN=$e
  state_save
  return 1
}

# ── commands ─────────────────────────────────────────────────────────────────

usage() {
  cat <<'EOF'
usage: image-updater <app> [--check | --status | --to <tag> | --hold on|off]

  (no flags)        one run: resolve target, idle-check, backup, pull,
                    switch tag, recreate, verify, roll back on failure
  --check           print current/target and whether an update is available;
                    changes nothing
  --status          print the persisted state (last phase, result, hold)
  --to <tag>        explicit one-off target, bypassing POLICY
  --hold on|off     manual hold: suppress automatic updates
  -h, --help        this text

exit: 0 ok / no update / deferred / held, 1 update failed or rolled back,
      2 configuration error
EOF
}

cmd_check() {
  load_config "$APP_NAME"
  validate_config 0
  local current target newer
  current=$(read_current_tag) || die "cannot read $TAG_VARIABLE from $TAG_FILE"
  target=$(resolve_target "$current") || die "could not resolve a target tag" 1
  newer=$(newer_available "$current" || true)

  printf 'app=%s\npolicy=%s\ncurrent=%s\ntarget=%s\n' "$APP" "$POLICY" "$current" "$target"
  if [ "$target" = latest ]; then
    printf 'update=unknown (policy=latest; run to refresh)\n'
  elif [ "$target" != "$current" ]; then
    printf 'update=yes\n'
  else
    printf 'update=no\n'
  fi
  [ -n "$newer" ] && printf 'newer_outside_policy=%s (manual --to only)\n' "$newer"
  return 0
}

cmd_status() {
  load_config "$APP_NAME"
  state_reset
  state_load
  printf 'app=%s\nphase=%s\nresult=%s\ncurrent=%s\ntarget=%s\nprevious=%s\nbackup=%s\nhold_until=%s\nhold_tag=%s\nnewer_tag=%s\nlast_run=%s\nlast_ok=%s\n' \
    "$APP" "$ST_PHASE" "$ST_RESULT" \
    "$(read_current_tag 2>/dev/null || echo '?')" \
    "$ST_TARGET_TAG" "$ST_PREV_TAG" "$ST_BACKUP_PATH" \
    "$ST_HOLD_UNTIL" "$ST_HOLD_TAG" "$ST_NEWER_TAG" "$ST_LAST_RUN" "$ST_LAST_OK"
  [ -e "$HOLD_FILE" ] && printf 'manual_hold=on (%s)\n' "$HOLD_FILE"
  return 0
}

cmd_hold() {
  case ${1:-} in
    on)
      if ! { mkdir -p "$CONF_DIR" && : >"$HOLD_FILE"; } 2>/dev/null; then
        printf 'image-updater: cannot create %s (run with sudo?)\n' "$HOLD_FILE" >&2
        return 1
      fi
      chmod 600 "$HOLD_FILE" 2>/dev/null || true
      echo "hold ON ($HOLD_FILE): automatic updates suppressed"
      ;;
    off)
      if [ -e "$HOLD_FILE" ] && ! rm -f "$HOLD_FILE" 2>/dev/null; then
        printf 'image-updater: cannot remove %s (run with sudo?)\n' "$HOLD_FILE" >&2
        return 1
      fi
      echo "hold OFF"
      ;;
    *)
      echo "usage: image-updater <app> --hold on|off" >&2
      return 2
      ;;
  esac
}

main() {
  local app="" mode=run target="" explicit_to=0
  while [ $# -gt 0 ]; do
    case $1 in
      -h | --help) usage; return 0 ;;
      --check) mode=check; shift ;;
      --status) mode=status; shift ;;
      --run) mode=run; shift ;;
      --to)
        mode=run
        explicit_to=1
        shift
        [ $# -gt 0 ] || { usage >&2; return 2; }
        target=$1
        shift
        ;;
      --hold)
        mode=hold
        shift
        target=${1:-}
        [ -n "$target" ] && shift
        ;;
      -*) usage >&2; return 2 ;;
      *)
        if [ -n "$app" ]; then usage >&2; return 2; fi
        app=$1
        shift
        ;;
    esac
  done
  [ -n "$app" ] || { usage >&2; return 2; }
  case $app in *[!a-z0-9-]*) usage >&2; return 2 ;; esac
  APP_NAME=$app

  case $mode in
    check) cmd_check ;;
    status) cmd_status ;;
    hold) cmd_hold "$target" ;;
    run)
      if [ "$explicit_to" = 1 ]; then
        [ -n "$target" ] || { usage >&2; return 2; }
        cmd_run "$target"
      else
        cmd_run
      fi
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
  exit $?
fi
