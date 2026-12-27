#!/usr/bin/env bash
#
# scripts/install-updater.sh — install the pinned image updater for an app.
#
#   sudo ./scripts/install-updater.sh oc-agent
#   sudo ./scripts/install-updater.sh oc-agent --no-timer
#
# Idempotent. Installs:
#   /usr/local/sbin/image-updater                      (root 0755)
#   /etc/image-updater/<app>.env                       (root 0600, kept if present)
#   /usr/local/libexec/image-updater/<app>/*           (root 0755 adapters)
#   /etc/systemd/system/image-updater@.{service,timer} (0644)
# and enables image-updater@<app>.timer. The shipped policy is POLICY=pin, so
# the timer only checks and never updates until you change the policy.
#
set -euo pipefail

DOTFILES=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
APP=${1:-oc-agent}
NO_TIMER=0
[ "${2:-}" = "--no-timer" ] && NO_TIMER=1

log() { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die() {
  warn "$*"
  exit 1
}

[ "$(id -u)" -eq 0 ] || die "run with sudo"
case $APP in *[!a-z0-9-]*) die "invalid app name '$APP'" ;; esac

SRC_TEMPLATE="$DOTFILES/updater/$APP.env"
SRC_ADAPTERS="$DOTFILES/updater/$APP"
[ -f "$SRC_TEMPLATE" ] || die "no template at $SRC_TEMPLATE"

CONF_DIR=/etc/image-updater
ENV_FILE=$CONF_DIR/$APP.env
ADAPTER_DIR=/usr/local/libexec/image-updater/$APP

log "Installing image-updater"
install -d -m 0755 "$CONF_DIR"
install -d -m 0755 /var/lib/image-updater
install -d -m 0700 /var/backups/image-updater
install -d -m 0755 /usr/local/sbin
install -m 0755 "$DOTFILES/scripts/image-updater.sh" /usr/local/sbin/image-updater

if [ -f "$ENV_FILE" ]; then
  log "Keeping existing $ENV_FILE"
else
  install -m 0600 "$SRC_TEMPLATE" "$ENV_FILE"
  log "Created $ENV_FILE"
fi

if [ -d "$SRC_ADAPTERS" ]; then
  install -d -m 0755 "$ADAPTER_DIR"
  for f in "$SRC_ADAPTERS"/*; do
    [ -f "$f" ] || continue
    install -m 0755 -o root -g root "$f" "$ADAPTER_DIR/$(basename "$f")"
    log "Installed adapter $(basename "$f")"
  done
fi

install -m 0644 "$DOTFILES/systemd/image-updater@.service" \
  "$DOTFILES/systemd/image-updater@.timer" /etc/systemd/system/
systemctl daemon-reload

log "Current config"
sed -n 's/^\(POLICY\|IMAGE_REPO\|TAG_FILE\|TAG_VARIABLE\|SERVICE\|CONTAINER\)=.*/  &/p' "$ENV_FILE"

if [ "$NO_TIMER" -eq 0 ]; then
  log "Enabling image-updater@$APP.timer"
  systemctl enable --now "image-updater@$APP.timer"
  systemctl list-timers "image-updater@$APP.timer" --no-pager | head -3
else
  log "Timer not enabled (--no-timer)"
fi

log "Check (no changes)"
/usr/local/sbin/image-updater "$APP" --check || true

log "Next: see docs/updater.md (Rollout). Typical flow:"
log "  sudo image-updater $APP --check             # resolves policy, changes nothing"
log "  sudo image-updater $APP --to <tag>           # rehearse one version bump at a time"
log "  sudo image-updater $APP --status            # current/previous/result/hold"
log "  sudo image-updater $APP --hold on|off       # suppress automatic updates while working"
log "Only after rehearsal: set POLICY=patch in $ENV_FILE"
