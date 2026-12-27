#!/usr/bin/env bash
#
# scripts/doctor.sh — server doctor: watch the stack bottom-up, apply the
# narrowest safe fix, escalate only when the ladder is exhausted.
#
# Design: docs/doctor.md
#
#   server-doctor                 # one timed run (systemd timer)
#   server-doctor --explain       # layer diagnosis; changes nothing
#   server-doctor --history [N]   # recent journal records (default 50)
#   server-doctor --status        # status.txt, freshness-aware
#   server-doctor --maintenance on|off
#   server-doctor --reset         # human fix: clear counters, keep reboot caps
#   server-doctor --dry-run       # this run takes no action
#
# Config: /etc/server-doctor/env    policy, declarative values only
# Notify: /etc/homelab-health/env    NTFY_TOPIC / NTFY_URL (shared)
# State:  /var/lib/server-doctor/{state,journal,status.txt}
#
# Exit: 0 healthy or healed, 1 unresolved (alerted), 2 configuration error.
#
set -uo pipefail

STATE_DIR=${STATE_DIR:-/var/lib/server-doctor}
ENV_FILE=${ENV_FILE:-/etc/server-doctor/env}
HEALTH_ENV_FILE=${HEALTH_ENV_FILE:-/etc/homelab-health/env}
MAINT_FILE=${MAINT_FILE:-/etc/server-doctor/maintenance}
LOCK_FILE=${LOCK_FILE:-/run/server-doctor.lock}
STATE_FILE=$STATE_DIR/state
JOURNAL_FILE=$STATE_DIR/journal
STATUS_FILE=$STATE_DIR/status.txt
HOST_LABEL=${HOST_LABEL:-$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo host)}
DRY_RUN=${DRY_RUN:-0}
STATUS_MAX_AGE=300

# ── generic helpers ──────────────────────────────────────────────────────────

now() { date +%s; }

date_fmt() { date -u -d "@$1" "$2" 2>/dev/null || date -u -r "$1" "$2" 2>/dev/null; }

is_uint() { case ${1:-} in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

file_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

have() { command -v "$1" >/dev/null 2>&1; }

current_boot_id() {
  if [ -r /proc/sys/kernel/random/boot_id ]; then
    cat /proc/sys/kernel/random/boot_id
  else
    printf '%s-%s\n' "$(hostname 2>/dev/null)" "$(sysctl -n kern.boottime 2>/dev/null | tr -d ' ')"
  fi
}

dot_join() { printf '%s' "$1" | sed 's/  */ · /g'; }

# ── configuration ────────────────────────────────────────────────────────────

# Allowlisted KEY=VALUE parser. Assigns only known keys — a config file can
# never execute anything, and unknown keys are ignored.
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

load_config() {
  DOCTOR_MODE=${DOCTOR_MODE:-}
  REBOOT=${REBOOT:-}
  NTFY_TOPIC=${NTFY_TOPIC:-}
  NTFY_URL=${NTFY_URL:-}
  CLICK_URL=${CLICK_URL:-}

  parse_env_file "$HEALTH_ENV_FILE" "NTFY_TOPIC NTFY_URL CLICK_URL"
  parse_env_file "$ENV_FILE" \
    "DOCTOR_MODE REBOOT NET_PREFER WIFI_IFACE WIFI_SSID REQUIRED_STACKS \
     DNS_PROBE_NAMES DNS_FALLBACK TUNNEL_UNIT CLOUDFLARED_METRICS_URL \
     TUNNEL_ERROR_WINDOW_MIN TRAEFIK_PING_URL FAIL_THRESHOLD L2_AFTER_MIN \
     L3_AFTER_MIN COOLDOWN_MIN MAX_PER_HOUR L2_MAX_PER_30M REBOOT_MAX_PER_HOUR \
     REBOOT_MAX_PER_DAY POST_BOOT_GRACE_MIN HEALTHY_CLOSE_MIN JOURNAL_DAYS \
     DISK_LIMIT MIN_FREE_MB WAN_PING_TARGET WAN_TCP_TARGET WAN_HTTPS_URL \
     WPA_CTRL_INTERFACE_DIR"

  : "${DOCTOR_MODE:=observe}"
  : "${REBOOT:=off}"
  : "${NET_PREFER:=}"
  : "${WIFI_IFACE:=}"
  : "${WIFI_SSID:=}"
  : "${REQUIRED_STACKS:=}"
  : "${DNS_PROBE_NAMES:=one.one.one.one cloudflare.com}"
  : "${DNS_FALLBACK:=1.1.1.1}"
  : "${TUNNEL_UNIT:=cloudflared}"
  : "${CLOUDFLARED_METRICS_URL:=}"
  : "${TUNNEL_ERROR_WINDOW_MIN:=6}"
  : "${TRAEFIK_PING_URL:=http://127.0.0.1/ping}"
  : "${FAIL_THRESHOLD:=3}"
  : "${L2_AFTER_MIN:=10}"
  : "${L3_AFTER_MIN:=25}"
  : "${COOLDOWN_MIN:=5}"
  : "${MAX_PER_HOUR:=2}"
  : "${L2_MAX_PER_30M:=1}"
  : "${REBOOT_MAX_PER_HOUR:=1}"
  : "${REBOOT_MAX_PER_DAY:=2}"
  : "${POST_BOOT_GRACE_MIN:=10}"
  : "${HEALTHY_CLOSE_MIN:=30}"
  : "${JOURNAL_DAYS:=7}"
  : "${DISK_LIMIT:=85}"
  : "${MIN_FREE_MB:=512}"
  : "${WAN_PING_TARGET:=1.1.1.1}"
  : "${WAN_TCP_TARGET:=1.1.1.1}"
  : "${WAN_HTTPS_URL:=https://www.cloudflare.com/}"
  : "${WPA_CTRL_INTERFACE_DIR:=/run/wpa_supplicant}"
  : "${NTFY_URL:=https://ntfy.sh}"
  : "${CLICK_URL:=https://matiasagelvis.com}"

  # comma list -> space list, used by every loop below
  REQ_LIST=$(printf '%s' "$REQUIRED_STACKS" | tr ',' ' ')
}

config_error() {
  printf 'server-doctor: configuration error: %s\n' "$*" >&2
  exit 2
}

validate_config() {
  case $DOCTOR_MODE in observe | act) ;; *)
    config_error "DOCTOR_MODE must be 'observe' or 'act' (got '$DOCTOR_MODE')" ;;
  esac
  case $REBOOT in on | off) ;; *)
    config_error "REBOOT must be 'on' or 'off' (got '$REBOOT')" ;;
  esac
  local v val
  for v in FAIL_THRESHOLD L2_AFTER_MIN L3_AFTER_MIN COOLDOWN_MIN MAX_PER_HOUR \
    L2_MAX_PER_30M REBOOT_MAX_PER_HOUR REBOOT_MAX_PER_DAY POST_BOOT_GRACE_MIN \
    HEALTHY_CLOSE_MIN JOURNAL_DAYS DISK_LIMIT MIN_FREE_MB TUNNEL_ERROR_WINDOW_MIN; do
    val=${!v:-}
    is_uint "$val" || config_error "$v must be a non-negative integer (got '$val')"
  done
}

# ── notifier ─────────────────────────────────────────────────────────────────

notify() {
  local title=$1 prio=$2 tags=$3 body=$4
  [ -n "${NTFY_TOPIC:-}" ] || return 0
  have curl || return 0
  curl -s -o /dev/null --max-time 10 \
    -H "Title: $title" -H "Priority: $prio" -H "Tags: $tags" \
    -H "Click: ${CLICK_URL:-}" \
    -d "$body" "${NTFY_URL:-https://ntfy.sh}/$NTFY_TOPIC" >/dev/null 2>&1 || true
}

# ── persistent state ─────────────────────────────────────────────────────────

# All state is plain KEY=VALUE lines, parsed with a case statement (never eval).
state_reset_defaults() {
  ST_BOOT_ID=""
  ST_PHASE=HEALTHY
  ST_LAYER=""
  ST_CONSEC=0
  ST_RUNG=0
  ST_INCIDENT_START=0
  ST_GRACE_UNTIL=0
  ST_HEALTHY_SINCE=0
  ST_REBOOT_REQ=0
  ST_ATTEMPTS=""
  ST_REBOOTS=""
  ST_LAST_TRIM=0
  ST_SIDE=""
}

state_load() {
  [ -r "$STATE_FILE" ] || return 0
  local key val
  while IFS='=' read -r key val; do
    case $key in
      BOOT_ID) ST_BOOT_ID=$val ;;
      PHASE) ST_PHASE=$val ;;
      LAYER) ST_LAYER=$val ;;
      CONSEC) ST_CONSEC=${val:-0} ;;
      RUNG) ST_RUNG=${val:-0} ;;
      INCIDENT_START) ST_INCIDENT_START=${val:-0} ;;
      GRACE_UNTIL) ST_GRACE_UNTIL=${val:-0} ;;
      HEALTHY_SINCE) ST_HEALTHY_SINCE=${val:-0} ;;
      REBOOT_REQ) ST_REBOOT_REQ=${val:-0} ;;
      ATTEMPTS) ST_ATTEMPTS=$val ;;
      REBOOTS) ST_REBOOTS=$val ;;
      LAST_TRIM) ST_LAST_TRIM=${val:-0} ;;
      SIDE) ST_SIDE=$val ;;
    esac
  done <"$STATE_FILE"
}

state_save() {
  local tmp="$STATE_FILE.tmp.$$"
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  {
    printf 'BOOT_ID=%s\n' "$ST_BOOT_ID"
    printf 'PHASE=%s\n' "$ST_PHASE"
    printf 'LAYER=%s\n' "$ST_LAYER"
    printf 'CONSEC=%s\n' "$ST_CONSEC"
    printf 'RUNG=%s\n' "$ST_RUNG"
    printf 'INCIDENT_START=%s\n' "$ST_INCIDENT_START"
    printf 'GRACE_UNTIL=%s\n' "$ST_GRACE_UNTIL"
    printf 'HEALTHY_SINCE=%s\n' "$ST_HEALTHY_SINCE"
    printf 'REBOOT_REQ=%s\n' "$ST_REBOOT_REQ"
    printf 'ATTEMPTS=%s\n' "$ST_ATTEMPTS"
    printf 'REBOOTS=%s\n' "$ST_REBOOTS"
    printf 'LAST_TRIM=%s\n' "$ST_LAST_TRIM"
    printf 'SIDE=%s\n' "$ST_SIDE"
  } >"$tmp" || return 1
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$STATE_FILE"
}

# Action attempts are stored as space-separated "target@epoch" tokens.
attempt_list_prune() {
  local e t ts keep=""
  e=$(now)
  for t in $ST_ATTEMPTS; do
    ts=${t##*@}
    is_uint "$ts" || continue
    [ $((e - ts)) -le 86400 ] && keep="${keep}${keep:+ }$t"
  done
  ST_ATTEMPTS=$keep
}

attempt_count() { # target window_seconds
  local target=$1 window=$2 e t ts n=0
  e=$(now)
  for t in $ST_ATTEMPTS; do
    [ "${t%@*}" = "$target" ] || continue
    ts=${t##*@}
    is_uint "$ts" || continue
    [ $((e - ts)) -le "$window" ] && n=$((n + 1))
  done
  echo $n
}

attempt_last() { # target -> latest epoch, or 0
  local target=$1 e t ts best=0
  e=$(now)
  for t in $ST_ATTEMPTS; do
    [ "${t%@*}" = "$target" ] || continue
    ts=${t##*@}
    is_uint "$ts" || continue
    [ "$ts" -gt "$best" ] && best=$ts
  done
  echo $best
}

attempt_add() { ST_ATTEMPTS="${ST_ATTEMPTS}${ST_ATTEMPTS:+ }$1@$(now)"; attempt_list_prune; }

reboot_count() { # window_seconds
  local window=$1 e t n=0
  e=$(now)
  for t in $ST_REBOOTS; do
    is_uint "$t" || continue
    [ $((e - t)) -le "$window" ] && n=$((n + 1))
  done
  echo $n
}

reboot_caps_ok() {
  [ "$(reboot_count 3600)" -lt "$REBOOT_MAX_PER_HOUR" ] &&
    [ "$(reboot_count 86400)" -lt "$REBOOT_MAX_PER_DAY" ]
}

# ── probes (layer order matches scripts/net-check.sh) ────────────────────────

iface_exists() { [ -d "/sys/class/net/$1" ]; }
is_wifi_iface() { [ -d "/sys/class/net/$1/wireless" ]; }
carrier_up() {
  [ "$(cat "/sys/class/net/$1/carrier" 2>/dev/null)" = 1 ] &&
    [ "$(cat "/sys/class/net/$1/operstate" 2>/dev/null)" = up ]
}
global_v4() { ip -4 -o addr show dev "$1" scope global 2>/dev/null | grep -q 'inet '; }
wifi_connected() { iw dev "$1" link 2>/dev/null | grep -q '^Connected to'; }
wifi_ssid() { iw dev "$1" link 2>/dev/null | sed -n 's/^[[:space:]]*SSID: //p'; }
default_gw() { ip route show default 2>/dev/null | awk 'NR==1{print $3}'; }
default_dev() {
  ip route show default 2>/dev/null |
    awk 'NR==1{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

# Prefer the wired interface; fall back to Wi-Fi. Prefer an interface that also
# has a global IPv4, but remember a link-only candidate so the link layer can
# pass while the address layer fails.
choose_path() {
  local i kind list="" cand_if="" cand_kind=""
  for i in $NET_PREFER; do list="$list $i"; done
  [ -n "$WIFI_IFACE" ] && list="$list $WIFI_IFACE"
  for i in $list; do
    iface_exists "$i" || continue
    if is_wifi_iface "$i"; then
      wifi_connected "$i" || continue
      if [ -n "$WIFI_SSID" ] && [ "$(wifi_ssid "$i")" != "$WIFI_SSID" ]; then continue; fi
      kind=wifi
    else
      carrier_up "$i" || continue
      kind=ethernet
    fi
    if global_v4 "$i"; then
      PATH_IFACE=$i
      PATH_KIND=$kind
      return 0
    fi
    if [ -z "$cand_if" ]; then cand_if=$i cand_kind=$kind; fi
  done
  if [ -n "$cand_if" ]; then PATH_IFACE=$cand_if PATH_KIND=$cand_kind; fi
  [ -n "$PATH_IFACE" ]
}

probe_link() {
  choose_path
  if [ -n "$PATH_IFACE" ] && [ "$PATH_KIND" = wifi ]; then
    WIFI_SIGNAL=$(iw dev "$PATH_IFACE" link 2>/dev/null | awk '/signal:/{print $2}')
  fi
  [ -n "$PATH_IFACE" ]
}

probe_addr_route() {
  [ -n "$PATH_IFACE" ] || return 1
  global_v4 "$PATH_IFACE" || return 1
  local dev
  dev=$(default_dev)
  [ -n "$GATEWAY" ] || GATEWAY=$(default_gw)
  [ -n "$GATEWAY" ] && [ "$dev" = "$PATH_IFACE" ]
}

probe_lan() {
  [ -n "$GATEWAY" ] || GATEWAY=$(default_gw)
  [ -n "$GATEWAY" ] || return 1
  local out
  out=$(ping -c1 -W2 -q "$GATEWAY" 2>/dev/null) || return 1
  GW_RTT=$(printf '%s' "$out" |
    awk '/rtt|round-trip/ { split($0, a, "= "); split(a[2], b, "/"); print b[2] }')
  [ -n "$GW_RTT" ]
}

probe_wan() {
  local reachable=0 code
  if ping -c1 -W2 -q "$WAN_PING_TARGET" >/dev/null 2>&1; then
    reachable=1
  elif timeout 4 bash -c "</dev/tcp/$WAN_TCP_TARGET/443" >/dev/null 2>&1; then
    reachable=1
  fi
  [ "$reachable" = 1 ] || return 1
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$WAN_HTTPS_URL" 2>/dev/null)
  case $code in 2??) return 0 ;; *) return 1 ;; esac
}

probe_dns() {
  local name
  for name in $DNS_PROBE_NAMES; do
    timeout 5 getent hosts "$name" >/dev/null 2>&1 || return 1
  done
  return 0
}

probe_tunnel() {
  TUNNEL_DETAIL=""
  if ! systemctl is-active --quiet "$TUNNEL_UNIT" 2>/dev/null; then
    TUNNEL_DETAIL="unit-inactive"
    return 1
  fi
  if [ -n "$CLOUDFLARED_METRICS_URL" ]; then
    if curl -fsS --max-time 4 "$CLOUDFLARED_METRICS_URL" >/dev/null 2>&1; then
      TUNNEL_DETAIL="connected"
      return 0
    fi
    TUNNEL_DETAIL="not-ready"
    return 1
  fi
  # Weaker evidence: the unit is active, it registered at least once, and
  # nothing has warned recently. Prefer CLOUDFLARED_METRICS_URL when available.
  #
  # Capture the output before matching: `journalctl | grep -q` is unsafe under
  # pipefail (grep -q exits early, journalctl gets SIGPIPE -> 141), which would
  # make the registration check and the warning check lie.
  local all recent
  all=$(journalctl -u "$TUNNEL_UNIT" -n 200 --no-pager 2>/dev/null) || all=""
  case $all in
    *'Registered tunnel connection'*) ;;
    *)
      TUNNEL_DETAIL="unverified"
      return 1
      ;;
  esac
  recent=$(journalctl -u "$TUNNEL_UNIT" --since "-${TUNNEL_ERROR_WINDOW_MIN} min" \
    -p warning --no-pager 2>/dev/null) || recent=""
  # journalctl prints "-- No entries --" for an empty range.
  recent=$(printf '%s\n' "$recent" | awk '!/^-- / && NF')
  if [ -n "$recent" ]; then
    TUNNEL_DETAIL="warnings"
    return 1
  fi
  TUNNEL_DETAIL="connected (journal)"
  return 0
}

probe_proxy() {
  local ok=1 c st health code
  CONTAINER_FIELDS=""
  if ! timeout 10 docker info >/dev/null 2>&1; then
    DOCKER_DOWN=1
    return 1
  fi
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$TRAEFIK_PING_URL" 2>/dev/null)
  if [ "$code" = 200 ]; then PROXY_PING_OK=1; else ok=0; fi
  for c in $REQ_LIST; do
    st=$(timeout 5 docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null) || st=missing
    health=$(timeout 5 docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null)
    if [ "$st" = running ] && { [ -z "$health" ] || [ "$health" = healthy ]; }; then
      CONTAINER_FIELDS="${CONTAINER_FIELDS}${CONTAINER_FIELDS:+ }${c}=healthy"
    else
      CONTAINER_FIELDS="${CONTAINER_FIELDS}${CONTAINER_FIELDS:+ }${c}=unhealthy"
      BROKEN_CONTAINERS="${BROKEN_CONTAINERS}${BROKEN_CONTAINERS:+ }$c"
      ok=0
    fi
  done
  [ "$ok" = 1 ]
}

# Runs probes bottom-up; the first failing layer ends the diagnosis.
run_probes() {
  FAILLAYER=""
  PL1=skip PL2=skip PL3=skip PL4=skip PL5=skip PL6=skip PL7=skip
  PATH_IFACE="" PATH_KIND="" GATEWAY="" GW_RTT="" WIFI_SIGNAL=""
  BROKEN_CONTAINERS="" DOCKER_DOWN=0 PROXY_PING_OK=0 CONTAINER_FIELDS=""
  TUNNEL_DETAIL=""

  if probe_link; then PL1=ok; else PL1=fail FAILLAYER=link; return 0; fi
  if probe_addr_route; then PL2=ok; else PL2=fail FAILLAYER=addr; return 0; fi
  if probe_lan; then PL3=ok; else PL3=fail FAILLAYER=lan; return 0; fi
  if probe_wan; then PL4=ok; else PL4=fail FAILLAYER=wan; return 0; fi
  if probe_dns; then PL5=ok; else PL5=fail FAILLAYER=dns; return 0; fi
  if probe_tunnel; then PL6=ok; else PL6=fail FAILLAYER=tunnel; return 0; fi
  if probe_proxy; then PL7=ok; else PL7=fail FAILLAYER=apps; return 0; fi
  return 0
}

clock_synced() {
  local stratum
  stratum=$(chronyc tracking 2>/dev/null | awk -F': *' '/^Stratum/{print $2}')
  if is_uint "${stratum:-}" && [ "$stratum" -gt 0 ]; then return 0; fi
  [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ]
}

# Host sanity is a side check: it can alert, but it never starts the ladder.
side_checks() {
  local avail
  SIDE_PROBLEMS=""
  DISK_PCT=$(df -P / 2>/dev/null | awk 'NR==2{gsub("%", "", $5); print $5}')
  if is_uint "${DISK_PCT:-}" && [ "$DISK_PCT" -ge "$DISK_LIMIT" ]; then
    SIDE_PROBLEMS="${SIDE_PROBLEMS}${SIDE_PROBLEMS:+ }disk=${DISK_PCT}%"
  fi
  avail=$(awk '/^MemAvailable:/{print int($2 / 1024)}' /proc/meminfo 2>/dev/null)
  if is_uint "${avail:-}" && [ "$avail" -lt "$MIN_FREE_MB" ]; then
    SIDE_PROBLEMS="${SIDE_PROBLEMS}${SIDE_PROBLEMS:+ }mem_free=${avail}M"
  fi
  if ! clock_synced; then
    SIDE_PROBLEMS="${SIDE_PROBLEMS}${SIDE_PROBLEMS:+ }clock=unsynced"
  fi
}

# ── actions (fixed allowlist) ────────────────────────────────────────────────

actions_enabled() {
  [ "${DOCTOR_MODE:-observe}" = act ] && [ "${DRY_RUN:-0}" = 0 ] && [ "${MAINT:-0}" = 0 ]
}

perform_action() {
  local kind=$1 arg=${2:-}
  case $kind in
    wifi_reassociate)
      # wpa_cli needs the control socket directory; netplan may not use the
      # default, so try the configured dir, then the default, then bounce.
      if have wpa_cli &&
        { wpa_cli -p "$WPA_CTRL_INTERFACE_DIR" -i "$arg" reassociate >/dev/null 2>&1 ||
          wpa_cli -i "$arg" reassociate >/dev/null 2>&1; }; then
        :
      else
        ip link set dev "$arg" down 2>/dev/null || true
        sleep 2
        ip link set dev "$arg" up 2>/dev/null || true
      fi
      ;;
    dhcp_renew)
      networkctl renew "$arg" 2>/dev/null || {
        ip link set dev "$arg" down 2>/dev/null || true
        sleep 2
        ip link set dev "$arg" up 2>/dev/null || true
      }
      ;;
    netstack_restart)
      # Under netplan the interface's wpa_supplicant runs as
      # netplan-wpa-<iface>.service. The generic wpa_supplicant.service is a
      # different (-u -s) instance and does not own this interface.
      local iface="${arg:-$WIFI_IFACE}"
      timeout 60 systemctl restart systemd-networkd >/dev/null 2>&1 || true
      if [ -n "$iface" ]; then
        timeout 60 systemctl restart "netplan-wpa-${iface}.service" >/dev/null 2>&1 ||
          timeout 60 systemctl restart wpa_supplicant.service >/dev/null 2>&1 || true
      fi
      ;;
    restart_unit) timeout 60 systemctl restart "$arg" ;;
    restart_container) timeout 60 docker restart "$arg" >/dev/null 2>&1 ;;
    restart_docker) timeout 90 systemctl restart docker ;;
    dns_fallback)
      if have resolvectl && [ -n "$arg" ]; then
        # shellcheck disable=SC2086
        resolvectl dns "$arg" $DNS_FALLBACK >/dev/null 2>&1 || true
      else
        systemctl restart systemd-resolved >/dev/null 2>&1 || true
      fi
      ;;
    reboot) systemctl reboot ;;
    *)
      printf 'server-doctor: refusing unknown action: %s\n' "$kind" >&2
      return 1
      ;;
  esac
}

# ── ladder ───────────────────────────────────────────────────────────────────

# True when a Wi-Fi interface is configured and (where sysfs is available) is
# actually wireless. Used when the path probe found nothing at all: a fully
# disassociated Wi-Fi interface is the case the ladder most needs to heal.
wifi_path_configured() {
  [ -n "$WIFI_IFACE" ] || return 1
  if [ -d /sys/class/net ]; then is_wifi_iface "$WIFI_IFACE" || return 1; fi
  return 0
}

# Fills L1_KIND/ARG/TARGET, L2_KIND/ARG/TARGET, L3_ALLOWED. Returns 1 when no
# local remedy exists at all (WAN down, wired-only link/gateway failure).
define_ladder() {
  local layer=$1 wifi_iface="$WIFI_IFACE"
  L1_KIND="" L1_ARG="" L1_TARGET=""
  L2_KIND="" L2_ARG="" L2_TARGET=""
  L3_ALLOWED=0 LADDER_REASON=""

  # A Wi-Fi path can come from NET_PREFER while WIFI_IFACE is unset; then the
  # interface to act on is PATH_IFACE.
  if [ -z "$wifi_iface" ] && [ "$PATH_KIND" = wifi ]; then wifi_iface=$PATH_IFACE; fi

  case $layer in
    link | lan)
      if [ -n "$wifi_iface" ] &&
        { [ "$PATH_KIND" = wifi ] || { [ -z "$PATH_KIND" ] && wifi_path_configured; }; }; then
        L1_KIND=wifi_reassociate L1_ARG=$wifi_iface L1_TARGET="wifi:$wifi_iface"
        L2_KIND=netstack_restart L2_ARG="$wifi_iface" L2_TARGET=netstack
        L3_ALLOWED=1
      else
        LADDER_REASON="alert only: wired link/gateway (cable, switch or router)"
        return 1
      fi
      ;;
    addr)
      if [ -n "$wifi_iface" ] &&
        { [ "$PATH_KIND" = wifi ] || { [ -z "$PATH_KIND" ] && wifi_path_configured; }; }; then
        L1_KIND=wifi_reassociate L1_ARG=$wifi_iface L1_TARGET="wifi:$wifi_iface"
        L2_KIND=netstack_restart L2_ARG="$wifi_iface" L2_TARGET=netstack
        L3_ALLOWED=1
      elif [ -n "$PATH_IFACE" ]; then
        L1_KIND=dhcp_renew L1_ARG=$PATH_IFACE L1_TARGET="dhcp:$PATH_IFACE"
        L2_KIND=netstack_restart L2_ARG="" L2_TARGET=netstack
        L3_ALLOWED=0
      else
        LADDER_REASON="no interface to act on"
        return 1
      fi
      ;;
    wan)
      LADDER_REASON="waiting: WAN down is upstream (ISP/router) — no local cure"
      return 1
      ;;
    dns)
      L1_KIND=restart_unit L1_ARG=systemd-resolved L1_TARGET=resolved
      L2_KIND=dns_fallback L2_ARG=$PATH_IFACE L2_TARGET=dnscache
      L3_ALLOWED=0
      ;;
    tunnel)
      L1_KIND=restart_unit L1_ARG=$TUNNEL_UNIT L1_TARGET=$TUNNEL_UNIT
      L3_ALLOWED=0
      ;;
    apps)
      if [ "$DOCKER_DOWN" = 1 ]; then
        # Docker daemon belongs to L2 by design.
        L2_KIND=restart_docker L2_ARG="" L2_TARGET=docker
        L3_ALLOWED=1
      else
        local c=""
        if [ -n "$BROKEN_CONTAINERS" ]; then
          c=${BROKEN_CONTAINERS%% *}
        elif [ "$PROXY_PING_OK" != 1 ] && [ -n "$REQ_LIST" ]; then
          c=${REQ_LIST%% *}
        fi
        if [ -n "$c" ]; then
          L1_KIND=restart_container L1_ARG=$c L1_TARGET="container:$c"
          L2_KIND=restart_docker L2_ARG="" L2_TARGET=docker
        else
          LADDER_REASON="proxy not answering and no container to restart"
          return 1
        fi
      fi
      ;;
    *)
      LADDER_REASON="unknown layer '$layer'"
      return 1
      ;;
  esac
  return 0
}

do_action() { # rung kind arg target epoch
  local rung=$1 kind=$2 arg=$3 target=$4 e=$5
  ST_RUNG=$rung
  LAST_ACTION="${kind}${arg:+ $arg}"
  if ! actions_enabled; then
    DISPOSITION="observe (would run L${rung}: ${kind}${arg:+ $arg})"
    return 0
  fi
  perform_action "$kind" "$arg" || true
  attempt_add "$target"
  DISPOSITION="action taken (L${rung}: ${kind}${arg:+ $arg})"
  notify "ubuntu: doctor L${rung}" high "wrench" \
    "Layer ${ST_LAYER} failing. Ran: ${kind}${arg:+ $arg} (target ${target}). Re-checking in 1m."
}

do_reboot() { # epoch
  local e=$1
  ST_RUNG=3
  LAST_ACTION=reboot
  if ! actions_enabled; then
    DISPOSITION="observe (would run L3: reboot)"
    return 0
  fi
  ST_REBOOTS="${ST_REBOOTS}${ST_REBOOTS:+ }${e}"
  ST_REBOOT_REQ=1
  DISPOSITION="rebooting"
  notify "ubuntu: doctor REBOOTING" urgent "rotating_light" \
    "Layer ${ST_LAYER} unresolved after L1/L2. Rebooting (caps: ${REBOOT_MAX_PER_HOUR}/h, ${REBOOT_MAX_PER_DAY}/24h)."
  state_save
  perform_action reboot ""
}

escalate() { # epoch reason
  local reason=$2
  if [ "$ST_PHASE" != ESCALATED ]; then
    ST_PHASE=ESCALATED
    notify "ubuntu: doctor ESCALATED" high "rotating_light" \
      "Layer ${ST_LAYER} still failing: ${reason}. No further automatic action until it recovers or 'server-doctor --reset'."
  fi
  DISPOSITION="escalated (${reason})"
}

heal() { # epoch
  local e=$1 age layer l1_avail=0 l1_cd=0 l2_avail=0 l2_cd=0
  age=$((e - ST_INCIDENT_START))
  layer=$ST_LAYER
  attempt_list_prune

  if ! define_ladder "$layer"; then
    DISPOSITION=$LADDER_REASON
    if [ "$ST_PHASE" != ESCALATED ]; then
      ST_PHASE=ESCALATED
      notify "ubuntu: doctor: ${layer} failing" high "warning" \
        "Layer ${layer} is failing with nothing local to fix: $LADDER_REASON"
    fi
    return 0
  fi

  if [ -n "$L1_KIND" ]; then
    local c last
    c=$(attempt_count "$L1_TARGET" 3600)
    last=$(attempt_last "$L1_TARGET")
    [ "$c" -lt "$MAX_PER_HOUR" ] && l1_avail=1
    [ $((e - last)) -ge $((COOLDOWN_MIN * 60)) ] && l1_cd=1
  fi
  if [ -n "$L2_KIND" ]; then
    local c2 last2
    c2=$(attempt_count "$L2_TARGET" 1800)
    last2=$(attempt_last "$L2_TARGET")
    [ "$c2" -lt "$L2_MAX_PER_30M" ] && l2_avail=1
    [ $((e - last2)) -ge $((L2_AFTER_MIN * 60)) ] && l2_cd=1
  fi

  if [ "$l1_avail" = 1 ] && [ "$l1_cd" = 1 ]; then
    do_action 1 "$L1_KIND" "$L1_ARG" "$L1_TARGET" "$e"
    return 0
  fi
  if [ -n "$L2_KIND" ] && [ "$l2_avail" = 1 ] && [ "$l2_cd" = 1 ] &&
    [ "$age" -ge $((L2_AFTER_MIN * 60)) ]; then
    do_action 2 "$L2_KIND" "$L2_ARG" "$L2_TARGET" "$e"
    return 0
  fi

  # L3 reboot: only after L1 (and L2, when defined) spent their budget.
  local l3_possible=0
  if [ "$L3_ALLOWED" = 1 ] && [ "${REBOOT:-off}" = on ] &&
    [ "$l1_avail" = 0 ] && { [ -z "$L2_KIND" ] || [ "$l2_avail" = 0 ]; } &&
    reboot_caps_ok; then
    l3_possible=1
  fi
  if [ "$l3_possible" = 1 ]; then
    if [ "$age" -ge $((L3_AFTER_MIN * 60)) ]; then
      do_reboot "$e"
    else
      DISPOSITION="waiting for L3 (~${L3_AFTER_MIN}m)"
    fi
    return 0
  fi

  # Nothing to do yet: say why instead of escalating.
  if [ "$l1_avail" = 1 ]; then
    DISPOSITION="cooldown (next L1 after ${COOLDOWN_MIN}m)"
    return 0
  fi
  if [ -n "$L2_KIND" ] && [ "$l2_avail" = 1 ] && [ "$age" -lt $((L2_AFTER_MIN * 60)) ]; then
    DISPOSITION="waiting for L2 (~${L2_AFTER_MIN}m)"
    return 0
  fi
  escalate "$e" "ladder exhausted at layer ${layer}"
}

# ── state machine ────────────────────────────────────────────────────────────

handle_failure() { # epoch
  local e=$1
  if [ "${MAINT:-0}" = 1 ]; then
    ST_PHASE=MAINTENANCE
    DISPOSITION=maintenance
    return 0
  fi

  case $ST_PHASE in
    ESCALATED)
      DISPOSITION="escalated (waiting for recovery or --reset)"
      return 0
      ;;
    POST_BOOT_GRACE)
      if [ "$e" -lt "$ST_GRACE_UNTIL" ]; then
        DISPOSITION="post-boot grace ($(( (ST_GRACE_UNTIL - e) / 60 ))m left)"
        return 0
      fi
      if [ "$ST_REBOOT_REQ" = 1 ]; then
        ST_REBOOT_REQ=0
        ST_PHASE=ESCALATED
        DISPOSITION="escalated (still failing after reboot)"
        notify "ubuntu: doctor ESCALATED" high "rotating_light" \
          "Layer ${FAILLAYER} still failing ${POST_BOOT_GRACE_MIN}m after reboot. Not rebooting again; manual intervention needed."
        return 0
      fi
      # A human rebooted mid-incident: resume the ladder, caps still apply.
      ST_PHASE=HEALING
      ST_LAYER=$FAILLAYER
      ST_CONSEC=$FAIL_THRESHOLD
      ;;
    MAINTENANCE)
      ST_PHASE=SUSPECT
      ST_LAYER=$FAILLAYER
      ST_CONSEC=1
      ST_RUNG=0
      ;;
    HEALTHY)
      ST_PHASE=SUSPECT
      ST_LAYER=$FAILLAYER
      ST_CONSEC=1
      ST_RUNG=0
      if [ "$FAIL_THRESHOLD" -le 1 ]; then ST_PHASE=HEALING; fi
      ;;
    SUSPECT)
      if [ "$ST_LAYER" != "$FAILLAYER" ]; then
        ST_LAYER=$FAILLAYER
        ST_CONSEC=1
        ST_RUNG=0
      else
        ST_CONSEC=$((ST_CONSEC + 1))
      fi
      if [ "$ST_CONSEC" -ge "$FAIL_THRESHOLD" ]; then
        ST_PHASE=HEALING
        notify "ubuntu: doctor: ${FAILLAYER} failing" high "warning" \
          "Layer ${FAILLAYER} failed ${ST_CONSEC} probes in a row. Evaluating remediation."
      fi
      ;;
    HEALING)
      if [ "$ST_LAYER" != "$FAILLAYER" ]; then
        ST_LAYER=$FAILLAYER
        ST_RUNG=0
      fi
      ;;
    *)
      ST_PHASE=SUSPECT
      ST_LAYER=$FAILLAYER
      ST_CONSEC=1
      ;;
  esac

  case $ST_PHASE in
    HEALING) heal "$e" ;;
    SUSPECT) DISPOSITION="waiting (${ST_CONSEC}/${FAIL_THRESHOLD})" ;;
    MAINTENANCE) DISPOSITION=maintenance ;;
  esac
}

side_notify_transition() {
  [ "${SIDE_PROBLEMS:-}" = "${ST_SIDE:-}" ] && return 0
  if [ -n "${SIDE_PROBLEMS:-}" ]; then
    notify "ubuntu: doctor host check" default "warning" \
      "Host sanity: $SIDE_PROBLEMS (alert only; no automatic action)"
  elif [ -n "${ST_SIDE:-}" ]; then
    notify "ubuntu: doctor host check recovered" low "white_check_mark" \
      "Host sanity is normal again."
  fi
  ST_SIDE=${SIDE_PROBLEMS:-}
}

# One timed run: load state, re-derive everything from probes, persist, notify.
run_once() {
  local e boot prev_phase prev_incident rc=0
  e=$(now)

  state_reset_defaults
  state_load
  boot=$(current_boot_id)

  if [ -n "$ST_BOOT_ID" ] && [ "$ST_BOOT_ID" != "$boot" ]; then
    ST_BOOT_ID=$boot
    ST_PHASE=POST_BOOT_GRACE
    ST_GRACE_UNTIL=$((e + POST_BOOT_GRACE_MIN * 60))
    ST_CONSEC=0
    ST_RUNG=0
  fi
  [ -z "$ST_BOOT_ID" ] && ST_BOOT_ID=$boot

  MAINT=0
  [ -e "$MAINT_FILE" ] && MAINT=1

  attempt_list_prune
  run_probes
  side_checks

  LAST_ACTION=""
  DISPOSITION=""
  prev_phase=$ST_PHASE
  prev_incident=$ST_INCIDENT_START

  if [ -z "$FAILLAYER" ]; then
    case $prev_phase in
      HEALING | ESCALATED | POST_BOOT_GRACE)
        if [ "$prev_incident" != 0 ]; then
          notify "ubuntu: doctor recovered" default "white_check_mark" \
            "All layers pass; incident from $(date_fmt "$prev_incident" '+%H:%M') UTC is closed."
        fi
        ;;
    esac
    if [ "$MAINT" = 1 ]; then DISPOSITION=maintenance; else DISPOSITION=healthy; fi
    ST_PHASE=HEALTHY
    ST_LAYER=""
    ST_RUNG=0
    ST_CONSEC=0
    ST_INCIDENT_START=0
    ST_GRACE_UNTIL=0
    ST_REBOOT_REQ=0
    [ "$ST_HEALTHY_SINCE" -eq 0 ] && ST_HEALTHY_SINCE=$e
    if [ $((e - ST_HEALTHY_SINCE)) -ge $((HEALTHY_CLOSE_MIN * 60)) ] && [ -n "$ST_ATTEMPTS" ]; then
      ST_ATTEMPTS=""   # healthy long enough: close the incident, reset attempts
    fi
    [ -n "${SIDE_PROBLEMS:-}" ] && rc=1
  else
    ST_HEALTHY_SINCE=0
    [ "$ST_INCIDENT_START" -eq 0 ] && ST_INCIDENT_START=$e
    handle_failure "$e"
    [ -z "$DISPOSITION" ] && DISPOSITION=waiting
    rc=1
  fi

  side_notify_transition
  journal_append "$e"
  write_status "$e"
  state_save
  return $rc
}

# ── journal + status ─────────────────────────────────────────────────────────

journal_trim() { # epoch
  local e=$1 cut
  [ "$ST_LAST_TRIM" -gt 0 ] && [ $((e - ST_LAST_TRIM)) -lt 3600 ] && return 0
  [ -f "$JOURNAL_FILE" ] || { ST_LAST_TRIM=$e; return 0; }
  cut=$((e - JOURNAL_DAYS * 86400))
  awk -F'|' -v cut="$cut" '$1 + 0 >= cut' "$JOURNAL_FILE" >"$JOURNAL_FILE.tmp" &&
    mv "$JOURNAL_FILE.tmp" "$JOURNAL_FILE"
  ST_LAST_TRIM=$e
}

journal_append() { # epoch
  local e=$1 ts line
  ts=$(date_fmt "$e" '+%Y-%m-%dT%H:%M:%SZ')
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  line="${e}|${ts}|boot=${ST_BOOT_ID:0:8}|phase=${ST_PHASE}|layer=${FAILLAYER:-none}|link=${PL1}|addr=${PL2}|lan=${PL3}|wan=${PL4}|dns=${PL5}|tunnel=${PL6}|apps=${PL7}|path=${PATH_KIND:-none}${PATH_IFACE:+:$PATH_IFACE}|gw=${GATEWAY:-none}|rtt=${GW_RTT:--}|wifi=${WIFI_SIGNAL:--}|disk=${DISK_PCT:-?}%|action=${LAST_ACTION:-none}|disp=${DISPOSITION}"
  printf '%s\n' "$line" >>"$JOURNAL_FILE"
  # The journal is read by the normal user via --history; the state file stays 0600.
  chmod 644 "$JOURNAL_FILE" 2>/dev/null || true
  journal_trim "$e"
}

tri() { case ${1:-skip} in ok) echo ok ;; fail) echo fail ;; *) echo skip ;; esac; }
tunval() {
  case ${PL6:-skip} in
    ok) echo connected ;;
    fail) echo down ;;
    *) echo skip ;;
  esac
}

write_status() { # epoch
  local e=$1 verdict parts rest line2 cf c
  if [ -z "$FAILLAYER" ] && [ -z "${SIDE_PROBLEMS:-}" ]; then verdict=OK; else verdict=DEGRADED; fi

  if [ -n "$FAILLAYER" ]; then
    parts="failing=${FAILLAYER} · since=$(date_fmt "$ST_INCIDENT_START" '+%H:%M') UTC ($(( (e - ST_INCIDENT_START) / 60 ))m) · disposition=${DISPOSITION}"
    [ "$ST_RUNG" -gt 0 ] && parts="${parts} · rung=${ST_RUNG}"
  elif [ -n "$DISPOSITION" ] && [ "$DISPOSITION" != healthy ]; then
    parts="disposition=${DISPOSITION}"
  else
    parts=""
  fi
  if [ -n "${SIDE_PROBLEMS:-}" ]; then
    parts="${parts:+$parts · }side=$(printf '%s' "$SIDE_PROBLEMS" | sed 's/ /,/g')"
  fi

  if [ "$PL7" != skip ]; then
    cf=$CONTAINER_FIELDS
  else
    cf=""
    for c in $REQ_LIST; do cf="${cf}${cf:+ }${c}=skip"; done
  fi

  rest="path=${PATH_KIND:-none} · gw=$(tri "$PL3") · wan=$(tri "$PL4") · dns=$(tri "$PL5") · tunnel=$(tunval) · proxy=$(tri "$PL7")"
  [ -n "$cf" ] && rest="${rest} · $(dot_join "$cf")"
  rest="${rest} · disk=${DISK_PCT:-?}% · doctor_age=0s"

  line2="$rest"
  [ -n "$parts" ] && line2="$parts · $rest"

  mkdir -p "$STATE_DIR" 2>/dev/null || true
  printf '%s · %s · %s UTC\n%s\nupdated=%s\n' \
    "$verdict" "$HOST_LABEL" "$(date_fmt "$e" '+%H:%M')" "$line2" "$e" >"$STATUS_FILE"
  chmod 644 "$STATUS_FILE" 2>/dev/null || true
}

# ── CLI commands ─────────────────────────────────────────────────────────────

usage() {
  cat <<'EOF'
usage: server-doctor [--dry-run] [command]

  (no command)            one timed run (what the systemd timer calls)
  --explain               print the layer diagnosis; changes nothing
  --history [N]           print the last N journal records (default 50)
  --status                print status.txt, or UNKNOWN when stale/missing
  --maintenance on|off    observe/log only while you work on the box
  --reset                 clear incident counters (keeps reboot caps)
  --dry-run               this run takes no action
  -h, --help              this text

exit: 0 healthy or healed, 1 unresolved (alerted), 2 configuration error
EOF
}

cmd_status() {
  local e age
  e=$(now)
  if [ ! -f "$STATUS_FILE" ]; then
    printf 'UNKNOWN · %s · %s UTC\n' "$HOST_LABEL" "$(date_fmt "$e" '+%H:%M')"
    printf 'doctor_age=never · the doctor has not written a status yet\n'
    return 1
  fi
  age=$((e - $(file_mtime "$STATUS_FILE")))
  if [ "$age" -lt 0 ]; then age=0; fi
  if [ "$age" -gt "$STATUS_MAX_AGE" ]; then
    printf 'UNKNOWN · %s · %s UTC\n' "$HOST_LABEL" "$(date_fmt "$e" '+%H:%M')"
    printf 'doctor_age=%ss · doctor is not reporting (stale status)\n' "$age"
    printf 'last seen: %s\n' "$(sed -n '1p' "$STATUS_FILE")"
    return 1
  fi
  sed "s/doctor_age=[0-9]*s/doctor_age=${age}s/" "$STATUS_FILE"
  return 0
}

cmd_history() {
  local n=${1:-50}
  is_uint "$n" || n=50
  if [ ! -f "$JOURNAL_FILE" ]; then
    echo "no journal yet ($JOURNAL_FILE)"
    return 0
  fi
  tail -n "$n" "$JOURNAL_FILE"
}

cmd_maintenance() {
  case ${1:-} in
    on)
      if ! { mkdir -p "$(dirname "$MAINT_FILE")" && : >"$MAINT_FILE"; } 2>/dev/null; then
        printf 'server-doctor: cannot create %s (run with sudo?)\n' "$MAINT_FILE" >&2
        return 1
      fi
      chmod 600 "$MAINT_FILE" 2>/dev/null || true
      echo "maintenance ON ($MAINT_FILE): observe and notify only, no actions"
      ;;
    off)
      if [ -e "$MAINT_FILE" ] && ! rm -f "$MAINT_FILE" 2>/dev/null; then
        printf 'server-doctor: cannot remove %s (run with sudo?)\n' "$MAINT_FILE" >&2
        return 1
      fi
      echo "maintenance OFF"
      ;;
    *)
      echo "usage: server-doctor --maintenance on|off" >&2
      return 2
      ;;
  esac
}

cmd_reset() {
  state_reset_defaults
  state_load
  ST_PHASE=HEALTHY
  ST_LAYER=""
  ST_CONSEC=0
  ST_RUNG=0
  ST_INCIDENT_START=0
  ST_GRACE_UNTIL=0
  ST_REBOOT_REQ=0
  ST_ATTEMPTS=""
  ST_HEALTHY_SINCE=0
  ST_SIDE=""
  if ! state_save; then
    printf 'server-doctor: cannot write %s (run with sudo?)\n' "$STATE_FILE" >&2
    return 1
  fi
  echo "incident counters cleared (reboot history kept: ${ST_REBOOTS:-none})"
}

cmd_explain() {
  state_reset_defaults
  state_load
  run_probes
  side_checks

  printf 'config: mode=%s reboot=%s dry_run=%s maintenance=%s\n' \
    "$DOCTOR_MODE" "$REBOOT" "$DRY_RUN" "$([ -e "$MAINT_FILE" ] && echo on || echo off)"
  printf 'state:  phase=%s layer=%s consec=%s rung=%s incident_start=%s reboots=[%s]\n' \
    "$ST_PHASE" "${ST_LAYER:-none}" "$ST_CONSEC" "$ST_RUNG" \
    "$(date_fmt "${ST_INCIDENT_START:-0}" '+%H:%M')" "${ST_REBOOTS:-none}"
  printf 'path:   %s %s (gateway %s, rtt %sms, wifi %s)\n' \
    "${PATH_KIND:-none}" "${PATH_IFACE:-}" "${GATEWAY:-none}" "${GW_RTT:--}" "${WIFI_SIGNAL:--}"

  printf '\nlayer   result  detail\n'
  printf '1 link  %-6s  %s\n' "$PL1" "${PATH_KIND:-no path} ${PATH_IFACE:-}"
  printf '2 addr  %-6s  %s\n' "$PL2" "${GATEWAY:-no default route}"
  printf '3 lan   %-6s  %s\n' "$PL3" "${GATEWAY:-no gateway}"
  printf '4 wan   %-6s  %s\n' "$PL4" "$WAN_HTTPS_URL"
  printf '5 dns   %-6s  %s\n' "$PL5" "$DNS_PROBE_NAMES"
  printf '6 tunnel %-5s  %s (%s)\n' "$PL6" "$TUNNEL_UNIT" "${TUNNEL_DETAIL:-n/a}"
  local proxy=skip
  if [ "$PL7" != skip ]; then
    if [ "$DOCKER_DOWN" = 1 ]; then proxy=docker-down
    elif [ "$PROXY_PING_OK" = 1 ]; then proxy=ok
    else proxy=fail
    fi
  fi
  printf '7 apps  %-6s  proxy=%s containers=[%s]\n' "$PL7" "$proxy" "${CONTAINER_FIELDS:-}"
  printf 'host    %-6s  disk=%s%% side=[%s]\n' \
    "$([ -z "${SIDE_PROBLEMS:-}" ] && echo ok || echo warn)" "${DISK_PCT:-?}" "${SIDE_PROBLEMS:-}"

  if [ -n "$FAILLAYER" ]; then
    printf '\nfailing layer: %s\n' "$FAILLAYER"
    if define_ladder "$FAILLAYER"; then
      [ -n "$L1_KIND" ] && printf '  L1: %s %s (target %s)\n' "$L1_KIND" "${L1_ARG:-}" "$L1_TARGET"
      [ -n "$L2_KIND" ] && printf '  L2: %s %s (target %s)\n' "$L2_KIND" "${L2_ARG:-}" "$L2_TARGET"
      [ "$L3_ALLOWED" = 1 ] && printf '  L3: reboot (REBOOT=%s)\n' "$REBOOT"
    else
      printf '  no ladder: %s\n' "$LADDER_REASON"
    fi
    return 1
  fi
  printf '\nall layers pass\n'
  [ -n "${SIDE_PROBLEMS:-}" ] && return 1
  return 0
}

lock_and_run() {
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  if have flock; then
    exec 9>"$LOCK_FILE" || return 2
    if ! flock -n 9; then
      printf 'server-doctor: another run holds %s\n' "$LOCK_FILE" >&2
      return 0
    fi
  fi
  run_once
}

main() {
  local rc=0 cmd="" arg=""
  while [ $# -gt 0 ]; do
    case $1 in
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h | --help)
        usage
        return 0
        ;;
      --history | --maintenance)
        cmd=$1
        shift
        # optional value, only when it does not look like another flag
        if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then
          arg=$1
          shift
        fi
        ;;
      --run | --explain | --status | --reset)
        cmd=$1
        shift
        ;;
      *)
        usage >&2
        return 2
        ;;
    esac
  done

  case $cmd in
    "" | --run)
      load_config
      validate_config
      lock_and_run
      rc=$?
      ;;
    --explain)
      load_config
      validate_config
      cmd_explain
      rc=$?
      ;;
    --history)
      cmd_history "${arg:-50}"
      rc=$?
      ;;
    --status)
      cmd_status
      rc=$?
      ;;
    --maintenance)
      cmd_maintenance "${arg:-}"
      rc=$?
      ;;
    --reset)
      cmd_reset
      rc=$?
      ;;
  esac
  return $rc
}

# Sourced by scripts/doctor-selftest.sh: define everything, run nothing.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "$(basename "$0")" in
    server-status) cmd_status; exit $? ;;
  esac
  main "$@"
  exit $?
fi
