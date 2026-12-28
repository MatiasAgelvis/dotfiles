#!/usr/bin/env bash
#
# scripts/lid-blank.sh — turn the laptop panel off when the lid closes and back
# on when it opens, without suspending the server.
#
#   lid-blank --once    # apply the current lid state and exit (test/oneshot)
#   lid-blank           # watch the lid state and apply changes (systemd)
#
# Preferred watcher: events from the lid input switch (EV_SW/SW_LID) via
# lid-blank-evdev.py — a blocking read, near-zero CPU while idle.
# Fallback: poll the lid state once every 2s (logind D-Bus property, then
# /proc/acpi/button/lid/*/state).
#
# Panel control: /sys/class/backlight/*/bl_power (4 off / 0 on) plus
# /sys/class/graphics/fb0/blank (1/0). On this kernel fb0/blank=4 is clamped to
# normal blank and leaves the backlight powered, so bl_power is what actually
# turns the panel off.
#
# logind is intentionally left at HandleLidSwitch=ignore: it must not suspend
# or power off the box, it only reports the lid state we act on.
#
set -u

EVDEV_HELPER=${LID_BLANK_EVDEV:-/usr/local/libexec/lid-blank-evdev.py}

state() {
  local v f
  if command -v busctl >/dev/null 2>&1; then
    v=$(busctl get-property org.freedesktop.login1 /org/freedesktop/login1 \
      org.freedesktop.login1.Manager LidClosed 2>/dev/null) || v=""
    case $v in
      "b true")
        printf 'closed'
        return 0
        ;;
      "b false")
        printf 'open'
        return 0
        ;;
    esac
  fi
  for f in /proc/acpi/button/lid/*/state; do
    [ -r "$f" ] || continue
    case $(cat "$f" 2>/dev/null) in
      *closed*)
        printf 'closed'
        return 0
        ;;
      *open*)
        printf 'open'
        return 0
        ;;
    esac
  done
  printf 'unknown'
}

apply() { # closed|open
  local b want_blank want_power
  if [ "$1" = closed ]; then
    want_blank=1
    want_power=4
  else
    want_blank=0
    want_power=0
  fi
  if [ -w /sys/class/graphics/fb0/blank ]; then
    echo "$want_blank" >/sys/class/graphics/fb0/blank 2>/dev/null || true
  fi
  for b in /sys/class/backlight/*/bl_power; do
    [ -w "$b" ] && echo "$want_power" >"$b" 2>/dev/null || true
  done
}

# Find the /dev/input/eventN for the lid switch (input device named *lid*).
find_lid_event() {
  local f base ev
  for f in /sys/class/input/input*/name; do
    [ -r "$f" ] || continue
    case $(cat "$f" 2>/dev/null) in
      *[Ll][Ii][Dd]*) ;;
      *) continue ;;
    esac
    base=${f%/name}
    for ev in "$base"/event*; do
      [ -e "$ev" ] || continue
      if [ -e "/dev/input/${ev##*/}" ]; then
        printf '/dev/input/%s' "${ev##*/}"
        return 0
      fi
    done
  done
  return 1
}

log_state() {
  if [ "$1" = closed ]; then
    echo "lid closed -> panel off"
  else
    echo "lid open -> panel on"
  fi
}

if [ "${1:-}" = "--once" ]; then
  s=$(state)
  echo "lid: $s"
  [ "$s" = unknown ] && exit 1
  apply "$s"
  exit 0
fi

# ── preferred: event-driven via evdev (zero polling) ────────────────────────
s=$(state)
if [ "$s" != unknown ] && command -v python3 >/dev/null 2>&1 &&
  [ -r "$EVDEV_HELPER" ] && ev=$(find_lid_event) && [ -n "$ev" ]; then
  apply "$s"
  log_state "$s"
  echo "watching $ev via evdev"
  python3 "$EVDEV_HELPER" "$ev"
  rc=$?
  [ "$rc" -ne 3 ] && exit "$rc"
  echo "lid-blank: evdev unavailable, falling back to polling" >&2
fi

# ── fallback: poll every 2s ─────────────────────────────────────────────────
last=""
while :; do
  cur=$(state)
  if [ "$cur" = unknown ]; then
    echo "lid-blank: no lid state from logind LidClosed or /proc/acpi/button/lid" >&2
    exit 1
  fi
  if [ "$cur" != "$last" ]; then
    apply "$cur"
    log_state "$cur"
    last=$cur
  fi
  sleep 2
done
