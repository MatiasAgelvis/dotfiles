#!/usr/bin/env bash
#
# scripts/install-doctor.sh — install or upgrade the server doctor.
#
#   sudo ./scripts/install-doctor.sh          # install, enable timer
#   sudo ./scripts/install-doctor.sh --run    # ...and run once immediately
#
# Idempotent: re-run after editing scripts/doctor.sh or the systemd units.
# Installs an observe-only policy on first run (DOCTOR_MODE=observe,
# REBOOT=off); enabling actions is a deliberate edit of /etc/server-doctor/env.
#
# The repo is user-writable, so the script is *copied* to /usr/local/bin; the
# root-run copy is root-owned and cannot be changed by the normal user.
#
set -euo pipefail

DOTFILES=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
ENV_FILE=${ENV_FILE:-/etc/server-doctor/env}
HEALTH_ENV_FILE=${HEALTH_ENV_FILE:-/etc/homelab-health/env}
RUN_NOW=0
[ "${1:-}" = "--run" ] && RUN_NOW=1

log() { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die() {
  warn "$*"
  exit 1
}

[ "$(id -u)" -eq 0 ] || die "run with sudo"

log "Installing server-doctor"
install -d -m 0755 /etc/server-doctor
# 0755 so the normal user can read status.txt/journal; the state file inside
# stays 0600 root. (Older installs created this 0700 — fix that on upgrade.)
install -d -m 0755 /var/lib/server-doctor
chmod 0755 /var/lib/server-doctor
install -m 0755 "$DOTFILES/scripts/doctor.sh" /usr/local/bin/server-doctor
ln -sfn /usr/local/bin/server-doctor /usr/local/bin/server-status
install -m 0644 "$DOTFILES/systemd/server-doctor.service" \
  "$DOTFILES/systemd/server-doctor.timer" /etc/systemd/system/

if [ ! -f "$ENV_FILE" ]; then
  install -m 0600 /dev/null "$ENV_FILE"
  cat >"$ENV_FILE" <<'EOF'
# server-doctor policy. Root-owned; declarative values only — no command
# strings, no eval. See docs/doctor.md.
#
# Phase 0 (default): observe only. Probes, journal, status.txt and ntfy
# transitions run; no action is taken. Review for a week, then set
# DOCTOR_MODE=act to enable L1, and REBOOT=on only after a controlled test.
DOCTOR_MODE=observe

# L3 reboot rung. Explicit opt-in; keep off until the reboot policy is reviewed.
REBOOT=off

# Networking. NET_PREFER is tried first; WIFI_IFACE is the fallback path.
# Leave WIFI_SSID empty unless association should fail on a different AP.
NET_PREFER=enp1s0f0
WIFI_IFACE=wlp2s0b1
WIFI_SSID=

# Required containers (comma separated, exactly as `docker ps` names them).
# Confirmed on the box 2026-12-27. Note: restarting oc-sandbox kills active
# agent sessions; drop it here if a manual restart is preferred.
REQUIRED_STACKS=traefik,oc-sandbox

# cloudflared readiness. Confirmed on the box 2026-12-27: the metrics endpoint
# is enabled on 127.0.0.1:20241 and /ready answers when the tunnel is up.
# Leave empty to fall back to the weaker journal heuristic instead.
CLOUDFLARED_METRICS_URL=http://127.0.0.1:20241/ready

# wpa_cli control socket directory (only needed until WPA_CTRL_INTERFACE_DIR
# matches the interface's netplan wpa_supplicant config).
# WPA_CTRL_INTERFACE_DIR=/run/wpa_supplicant

# Thresholds (defaults shown; uncomment to override)
# FAIL_THRESHOLD=3          # consecutive failed probes before L1
# L2_AFTER_MIN=10           # incident age before L2
# L3_AFTER_MIN=25           # incident age before the reboot rung
# COOLDOWN_MIN=5            # between two L1 attempts on the same target
# MAX_PER_HOUR=2            # L1 attempts per target per hour
# L2_MAX_PER_30M=1          # L2 attempts per target per 30 minutes
# REBOOT_MAX_PER_HOUR=1
# REBOOT_MAX_PER_DAY=2
# POST_BOOT_GRACE_MIN=10
# HEALTHY_CLOSE_MIN=30
# JOURNAL_DAYS=7
# DISK_LIMIT=85
EOF
  log "Created $ENV_FILE (observe-only)"
else
  log "Keeping existing $ENV_FILE"
fi

if [ ! -r "$HEALTH_ENV_FILE" ]; then
  warn "$HEALTH_ENV_FILE is missing — probes and status.txt will work, but no"
  warn "notifications will be sent until NTFY_TOPIC is set (scripts/install-health.sh)."
fi

systemctl daemon-reload
systemctl enable --now server-doctor.timer

log "Diagnosis"
/usr/local/bin/server-doctor --explain || true

if [ "$RUN_NOW" -eq 1 ]; then
  log "Running one timed pass"
  systemctl start server-doctor.service
  journalctl -u server-doctor -n 20 --no-pager
fi

log "Schedule"
systemctl list-timers server-doctor.timer --no-pager | head -3

log "Done. Phase 0 is observe-only: watch 'server-doctor --history' for a"
log "week before setting DOCTOR_MODE=act in $ENV_FILE."
