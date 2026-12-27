#!/usr/bin/env bash
#
# scripts/doctor-selftest.sh — drive scripts/doctor.sh with fake probes, a fake
# clock and a fake boot ID. No root, no network, no system changes.
#
#     ./scripts/doctor-selftest.sh
#
# Covers the state machine and the remediation ladder from docs/doctor.md:
# transient blips, cooldown/caps, WAN-only, the Wi-Fi reboot rung with
# post-boot grace, container-scoped restarts, maintenance, dry-run, status
# freshness, a fully disassociated Wi-Fi interface, the tunnel journal
# fallback, file modes for the non-root reader, CLI edge cases and the
# allowlisted config parser.
#
set -uo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/doctor-selftest.XXXXXX" 2>/dev/null) || {
  echo "cannot create a temp dir (set TMPDIR to a writable location)" >&2
  exit 1
}
trap 'rm -rf "$TMP"' EXIT

export STATE_DIR=$TMP/var
export ENV_FILE=$TMP/doctor.env
export HEALTH_ENV_FILE=$TMP/health.env
export MAINT_FILE=$TMP/maintenance
export LOCK_FILE=$TMP/lock
export HOST_LABEL=ubuntu
mkdir -p "$STATE_DIR"
: >"$ENV_FILE"

# shellcheck source=scripts/doctor.sh
. "$REPO/scripts/doctor.sh"

# Saved before the fakes below replace probe_tunnel, so the real journal
# fallback can be exercised directly (§13).
REAL_PROBE_TUNNEL=$(declare -f probe_tunnel)

# ── assertions ───────────────────────────────────────────────────────────────

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$*"; }
is() {
  if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (expected '$2', got '$3')"; fi
}
contains() {
  if grep -q -- "$2" "$3" 2>/dev/null; then ok "$1"; else no "$1 (missing '$2')"; fi
}
lacks() {
  if grep -q -- "$2" "$3" 2>/dev/null; then no "$1 (unexpected '$2')"; else ok "$1"; fi
}
count() {
  if [ -f "$1" ]; then wc -l <"$1" | tr -d ' '; else echo 0; fi
}
sval() { sed -n "s/^$1=//p" "$STATE_FILE" 2>/dev/null; }
perm() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || echo '?'; }

# ── fake world ───────────────────────────────────────────────────────────────

ACTION_LOG=$TMP/actions.log
NOTIFY_LOG=$TMP/notify.log

T_EPOCH=1700000000
T_BOOT=boot-a
now() { echo "$T_EPOCH"; }
current_boot_id() { echo "$T_BOOT"; }
notify() { printf '%s | %s | %s\n' "$1" "$2" "$4" >>"$NOTIFY_LOG"; }
perform_action() { printf '%s %s\n' "$1" "${2:-}" >>"$ACTION_LOG"; }

P_LINK=ok P_ADDR=ok P_LAN=ok P_WAN=ok P_DNS=ok P_TUNNEL=ok P_APPS=ok
T_PATH_KIND=wifi T_PATH_IFACE=wlp2s0b1
T_BROKEN="" T_DOCKER_DOWN=0 T_PROXY_OK=1 T_SIDE=""

# Deterministic across hosts: on Linux /sys/class/net exists and the fake
# interface name doesn't, which would defeat wifi_path_configured().
is_wifi_iface() { return 0; }

probe_link() {
  PATH_IFACE=$T_PATH_IFACE
  PATH_KIND=$T_PATH_KIND
  [ "$P_LINK" = ok ]
}
probe_addr_route() {
  GATEWAY=192.168.1.1
  [ "$P_ADDR" = ok ]
}
probe_lan() {
  GW_RTT=1.5
  [ "$P_LAN" = ok ]
}
probe_wan() { [ "$P_WAN" = ok ]; }
probe_dns() { [ "$P_DNS" = ok ]; }
probe_tunnel() {
  if [ "$P_TUNNEL" = ok ]; then TUNNEL_DETAIL=connected; else TUNNEL_DETAIL=not-ready; fi
  [ "$P_TUNNEL" = ok ]
}
probe_proxy() {
  BROKEN_CONTAINERS=$T_BROKEN
  DOCKER_DOWN=$T_DOCKER_DOWN
  PROXY_PING_OK=$T_PROXY_OK
  CONTAINER_FIELDS=""
  local c
  for c in $REQ_LIST; do
    case " ${T_BROKEN} " in
      *" $c "*) CONTAINER_FIELDS="${CONTAINER_FIELDS}${CONTAINER_FIELDS:+ }${c}=unhealthy" ;;
      *) CONTAINER_FIELDS="${CONTAINER_FIELDS}${CONTAINER_FIELDS:+ }${c}=healthy" ;;
    esac
  done
  [ "$P_APPS" = ok ]
}
side_checks() {
  SIDE_PROBLEMS=$T_SIDE
  DISK_PCT=4
}

reset_world() {
  rm -f "$STATE_FILE" "$JOURNAL_FILE" "$STATUS_FILE" "$ACTION_LOG" "$NOTIFY_LOG" "$MAINT_FILE"
  T_EPOCH=1700000000
  T_BOOT=boot-a
  P_LINK=ok P_ADDR=ok P_LAN=ok P_WAN=ok P_DNS=ok P_TUNNEL=ok P_APPS=ok
  T_PATH_KIND=wifi T_PATH_IFACE=wlp2s0b1
  T_BROKEN="" T_DOCKER_DOWN=0 T_PROXY_OK=1 T_SIDE=""
  DOCTOR_MODE=observe REBOOT=off DRY_RUN=0
  NET_PREFER=enp1s0f0 WIFI_IFACE=wlp2s0b1 WIFI_SSID=
  CLOUDFLARED_METRICS_URL=""
  REQUIRED_STACKS="" REQ_LIST="" FAIL_THRESHOLD=3
  : >"$ENV_FILE"
}

tick() { # [advance_seconds]
  [ -n "${1:-}" ] && T_EPOCH=$((T_EPOCH + $1))
  load_config
  validate_config
  run_once
  RC=$?
}

# ── 1. healthy ───────────────────────────────────────────────────────────────

printf '\n== healthy\n'
reset_world
tick
is "healthy run exits 0" 0 "$RC"
is "phase HEALTHY" HEALTHY "$(sval PHASE)"
is "no actions" 0 "$(count "$ACTION_LOG")"
is "no alerts" 0 "$(count "$NOTIFY_LOG")"
contains "status starts OK" '^OK · ubuntu ·' "$STATUS_FILE"
contains "status has path=wifi" 'path=wifi' "$STATUS_FILE"
contains "status has doctor_age" 'doctor_age=0s' "$STATUS_FILE"
contains "status has updated epoch" '^updated=' "$STATUS_FILE"

# ── 2. a single failed probe is noise ────────────────────────────────────────

printf '\n== transient failure\n'
reset_world
P_TUNNEL=fail
tick 60
is "failing run exits 1" 1 "$RC"
is "phase SUSPECT" SUSPECT "$(sval PHASE)"
is "consec is 1" 1 "$(sval CONSEC)"
is "no action on one failed probe" 0 "$(count "$ACTION_LOG")"
is "no alert on one failed probe" 0 "$(count "$NOTIFY_LOG")"
P_TUNNEL=ok
tick 60
is "back to HEALTHY" HEALTHY "$(sval PHASE)"
is "still no alert" 0 "$(count "$NOTIFY_LOG")"
is "incident cleared" 0 "$(sval INCIDENT_START)"

# ── 3. tunnel ladder: L1, cooldown, cap, escalation, recovery ────────────────

printf '\n== tunnel: restart, cooldown, cap, escalate\n'
reset_world
DOCTOR_MODE=act
P_TUNNEL=fail
tick 60
tick 60
is "no action before the threshold" 0 "$(count "$ACTION_LOG")"
tick 60
is "phase HEALING at threshold" HEALING "$(sval PHASE)"
contains "L1 restarts cloudflared" 'restart_unit cloudflared' "$ACTION_LOG"
is "one action so far" 1 "$(count "$ACTION_LOG")"
contains "confirmed failure notified" 'failed 3 probes' "$NOTIFY_LOG"
contains "action notified" 'doctor L1' "$NOTIFY_LOG"
tick 60
is "cooldown blocks an immediate repeat" 1 "$(count "$ACTION_LOG")"
tick 300
is "second L1 attempt after cooldown" 2 "$(count "$ACTION_LOG")"
tick 300
is "hourly cap reached, no third action" 2 "$(count "$ACTION_LOG")"
is "escalates when ladder is exhausted" ESCALATED "$(sval PHASE)"
contains "escalation notified" 'ESCALATED' "$NOTIFY_LOG"
tick 60
is "no action while escalated" 2 "$(count "$ACTION_LOG")"
P_TUNNEL=ok
tick 60
is "recovery returns to HEALTHY" HEALTHY "$(sval PHASE)"
contains "recovery notified" 'recovered' "$NOTIFY_LOG"

# ── 4. WAN is never healed locally and never reboots ─────────────────────────

printf '\n== WAN-only\n'
reset_world
DOCTOR_MODE=act
REBOOT=on
P_WAN=fail
tick 60
tick 60
tick 60
is "WAN escalates" ESCALATED "$(sval PHASE)"
is "no local action for WAN" 0 "$(count "$ACTION_LOG")"
contains "WAN escalation reason" 'nothing local to fix' "$NOTIFY_LOG"
tick 3600
is "still no action an hour later" 0 "$(count "$ACTION_LOG")"
lacks "never reboots for WAN" '^reboot' "$ACTION_LOG"

# ── 5. Wi-Fi link: L1 → L2 → reboot → grace → escalate ───────────────────────

printf '\n== wifi link: reassociate, netstack, reboot, grace\n'
reset_world
DOCTOR_MODE=act
REBOOT=on
P_LINK=fail
tick 60
tick 60
tick 60
contains "L1 reassociates" 'wifi_reassociate wlp2s0b1' "$ACTION_LOG"
tick 300
is "second L1 after cooldown" 2 "$(count "$ACTION_LOG")"
tick 300
contains "L2 restarts the network stack" 'netstack_restart' "$ACTION_LOG"
tick 300
is "waits for the L3 window" 3 "$(count "$ACTION_LOG")"
contains "journal records waiting" 'waiting for L3' "$JOURNAL_FILE"
tick 300
tick 300
contains "L3 reboots" '^reboot' "$ACTION_LOG"
is "reboot requested in state" 1 "$(sval REBOOT_REQ)"
contains "reboot notified" 'REBOOTING' "$NOTIFY_LOG"

T_BOOT=boot-b
tick 60
is "new boot enters POST_BOOT_GRACE" POST_BOOT_GRACE "$(sval PHASE)"
is "no action during grace" 4 "$(count "$ACTION_LOG")"
tick 300
is "still in grace at +5m" POST_BOOT_GRACE "$(sval PHASE)"
is "still no action in grace" 4 "$(count "$ACTION_LOG")"
tick 301
is "still failing after grace escalates" ESCALATED "$(sval PHASE)"
contains "post-boot escalation notified" 'Not rebooting again' "$NOTIFY_LOG"
is "no second reboot" 4 "$(count "$ACTION_LOG")"
lacks "reboot count is 1" 'reboot.*reboot' "$STATE_FILE"

cmd_reset >/dev/null
is "reset clears phase" HEALTHY "$(sval PHASE)"
is "reset clears attempts" "" "$(sval ATTEMPTS)"
is "reset keeps reboot history" 1 "$([ -n "$(sval REBOOTS)" ] && echo 1 || echo 0)"

# ── 6. one broken container: restart it, not Docker ──────────────────────────

printf '\n== container scope\n'
reset_world
DOCTOR_MODE=act
REQUIRED_STACKS="traefik,oc-sandbox"
P_APPS=fail
T_BROKEN="oc-sandbox"
P_TUNNEL=ok
tick 60
tick 60
tick 60
contains "restarts the broken container" 'restart_container oc-sandbox' "$ACTION_LOG"
lacks "does not restart docker for one container" 'restart_docker' "$ACTION_LOG"
contains "status lists container health" 'oc-sandbox=unhealthy' "$STATUS_FILE"

# ── 7. Docker daemon unresponsive is an L2 action ────────────────────────────

printf '\n== docker daemon down\n'
reset_world
DOCTOR_MODE=act
REBOOT=off
REQUIRED_STACKS="traefik"
P_APPS=fail
T_DOCKER_DOWN=1
tick 60
tick 60
tick 60
is "no L1 when docker is the failing layer" 0 "$(count "$ACTION_LOG")"
tick 300
tick 200
contains "restarts docker at L2" 'restart_docker' "$ACTION_LOG"
lacks "does not reboot for docker" '^reboot' "$ACTION_LOG"
tick 60
is "escalates after docker restart" ESCALATED "$(sval PHASE)"

# ── 8. maintenance mode ──────────────────────────────────────────────────────

printf '\n== maintenance\n'
reset_world
DOCTOR_MODE=act
REBOOT=on
: >"$MAINT_FILE"
P_TUNNEL=fail
tick 60
tick 60
tick 60
tick 60
is "phase MAINTENANCE" MAINTENANCE "$(sval PHASE)"
is "no actions in maintenance" 0 "$(count "$ACTION_LOG")"
contains "status shows maintenance disposition" 'disposition=maintenance' "$STATUS_FILE"
rm -f "$MAINT_FILE"
tick 60
tick 60
tick 60
is "heals once maintenance ends" HEALING "$(sval PHASE)"
contains "heals with L1 after maintenance" 'restart_unit cloudflared' "$ACTION_LOG"

# ── 9. dry-run ───────────────────────────────────────────────────────────────

printf '\n== dry-run\n'
reset_world
DOCTOR_MODE=act
DRY_RUN=1
P_TUNNEL=fail
tick 60
tick 60
tick 60
is "dry-run takes no action" 0 "$(count "$ACTION_LOG")"
contains "dry-run records what it would do" 'would run L1' "$JOURNAL_FILE"

# ── 10. host sanity is alert-only ────────────────────────────────────────────

printf '\n== host sanity\n'
reset_world
T_SIDE="disk=91%"
tick 60
is "side check degrades the verdict" 1 "$RC"
contains "status is DEGRADED" '^DEGRADED' "$STATUS_FILE"
is "no ladder for a side check" HEALTHY "$(sval PHASE)"
n1=$(count "$NOTIFY_LOG")
tick 60
is "side alert is not repeated" "$n1" "$(count "$NOTIFY_LOG")"
T_SIDE=""
tick 60
contains "side recovery notified" 'host check recovered' "$NOTIFY_LOG"

# ── 11. status freshness ─────────────────────────────────────────────────────

printf '\n== status freshness\n'
reset_world
tick
file_mtime() { echo $((T_EPOCH - 30)); }
cmd_status >"$TMP/status.fresh" 2>&1
is "fresh status exits 0" 0 "$?"
contains "fresh status rewrites doctor_age" 'doctor_age=30s' "$TMP/status.fresh"
file_mtime() { echo $((T_EPOCH - 600)); }
cmd_status >"$TMP/status.stale" 2>&1
is "stale status exits 1" 1 "$?"
contains "stale status is UNKNOWN" '^UNKNOWN' "$TMP/status.stale"
file_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

# ── 12. wifi fully disassociated ────────────────────────────────────────────

printf '\n== wifi fully disassociated\n'
reset_world
DOCTOR_MODE=act
REBOOT=on
T_PATH_KIND=""
T_PATH_IFACE=""
P_LINK=fail
tick 60
tick 60
tick 60
is "disassociated wifi still heals" HEALING "$(sval PHASE)"
contains "reassociates the configured wifi iface" 'wifi_reassociate wlp2s0b1' "$ACTION_LOG"
contains "status path is none" 'path=none' "$STATUS_FILE"
lacks "does not treat it as wired" 'wired link/gateway' "$JOURNAL_FILE"

# Wi-Fi discovered via NET_PREFER while WIFI_IFACE is unset: act on PATH_IFACE.
reset_world
DOCTOR_MODE=act
WIFI_IFACE=""
T_PATH_KIND=wifi
T_PATH_IFACE=wlp9x
P_LINK=fail
tick 60
tick 60
tick 60
contains "wifi path from NET_PREFER uses PATH_IFACE" 'wifi_reassociate wlp9x' "$ACTION_LOG"

# Wi-Fi path with neither interface configured: never emit an empty argument.
reset_world
DOCTOR_MODE=act
WIFI_IFACE=""
T_PATH_KIND=wifi
T_PATH_IFACE=""
P_LINK=fail
tick 60
tick 60
tick 60
is "no iface anywhere escalates" ESCALATED "$(sval PHASE)"
is "no empty-argument action" 0 "$(count "$ACTION_LOG")"

# ── 13. tunnel journal fallback ──────────────────────────────────────────────

printf '\n== tunnel journal fallback\n'
reset_world
load_config
CLOUDFLARED_METRICS_URL=""
TUNNEL_UNIT=cloudflared
eval "${REAL_PROBE_TUNNEL/probe_tunnel/__real_probe_tunnel}"
systemctl() { return 0; }
journalctl() {
  case "$*" in
    *'-p warning'*) cat "$TMP/journal_warn" ;;
    *) cat "$TMP/journal_all" ;;
  esac
}
printf 'msg="Registered tunnel connection" connIndex=0\n' >"$TMP/journal_all"
: >"$TMP/journal_warn"
__real_probe_tunnel
is "journal fallback connects" 0 "$?"
is "journal fallback detail" 'connected (journal)' "$TUNNEL_DETAIL"
printf 'warning: something broke\n' >"$TMP/journal_warn"
__real_probe_tunnel
is "recent warning fails the fallback" 1 "$?"
is "warning detail" warnings "$TUNNEL_DETAIL"
: >"$TMP/journal_warn"
printf -- '-- No entries --\n' >"$TMP/journal_all"
__real_probe_tunnel
is "no registration line fails" 1 "$?"
is "unverified detail" unverified "$TUNNEL_DETAIL"
unset -f systemctl journalctl

# ── 14. empty REQUIRED_STACKS ────────────────────────────────────────────────

printf '\n== empty REQUIRED_STACKS\n'
reset_world
DOCTOR_MODE=act
P_APPS=ok
tick 60
is "empty container list still healthy" 0 "$RC"
lacks "no container fields in status" '=healthy' "$STATUS_FILE"
reset_world
DOCTOR_MODE=act
P_APPS=fail
T_PROXY_OK=0
tick 60
tick 60
tick 60
is "proxy down with no list escalates" ESCALATED "$(sval PHASE)"
is "no action without a container to restart" 0 "$(count "$ACTION_LOG")"

# ── 15. file modes for the non-root reader ───────────────────────────────────

printf '\n== file modes\n'
reset_world
DOCTOR_MODE=act
tick 60
is "status.txt is world-readable" 644 "$(perm "$STATUS_FILE")"
is "journal is world-readable" 644 "$(perm "$JOURNAL_FILE")"
is "state is root-only" 600 "$(perm "$STATE_FILE")"

# ── 16. CLI edge cases ───────────────────────────────────────────────────────

printf '\n== CLI edge cases\n'
reset_world
old_maint=$MAINT_FILE
MAINT_FILE=/dev/null/blocked/maintenance
cmd_maintenance on >/dev/null 2>&1
is "maintenance on fails when it cannot write" 1 "$?"
MAINT_FILE=$old_maint
old_state=$STATE_FILE
STATE_FILE=/dev/null/blocked/state
cmd_reset >/dev/null 2>&1
is "reset fails when it cannot write state" 1 "$?"
STATE_FILE=$old_state
reset_world
main --explain --dry-run >/dev/null 2>&1
is "--dry-run after a command is accepted" 0 "$?"
is "--dry-run is honored" 1 "$DRY_RUN"

# ── 17. config parser is declarative ─────────────────────────────────────────

printf '\n== config\n'
reset_world
printf 'DOCTOR_MODE=act\nEVIL=$(touch %s/pwned)\nFAIL_THRESHOLD=2\n# comment\n' "$TMP" >"$ENV_FILE"
tick 60
is "allowlisted key applied" act "$DOCTOR_MODE"
is "numeric key applied" 2 "$FAIL_THRESHOLD"
if [ -e "$TMP/pwned" ]; then no "config value was executed"; else ok "config value was not executed"; fi
(load_config; DOCTOR_MODE=bogus; validate_config) >/dev/null 2>&1
is "invalid mode exits 2" 2 "$?"

# ── summary ──────────────────────────────────────────────────────────────────

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
