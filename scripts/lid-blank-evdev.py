#!/usr/bin/env python3
"""lid-blank-evdev.py — event-driven lid → panel control (near-zero CPU).

Reads EV_SW / SW_LID events from the lid's input device (blocking read, no
polling) and powers the panel backlight/blank off when the lid closes and back
on when it opens. The wrapper (scripts/lid-blank.sh) applies the initial state
before exec'ing this.

Usage: lid-blank-evdev.py /dev/input/eventN
"""
import glob
import os
import struct
import sys

EV_SW = 0x05
SW_LID = 0x00
SYS = os.environ.get("LID_BLANK_SYSFS", "")  # test hook: prefix for a fake sysfs


def write(path, value):
    try:
        with open(SYS + path, "w") as fh:
            fh.write(str(value))
    except OSError:
        pass


def apply(closed):
    write("/sys/class/graphics/fb0/blank", 1 if closed else 0)
    for path in glob.glob(SYS + "/sys/class/backlight/*/bl_power"):
        write(path[len(SYS):], 4 if closed else 0)
    print(
        "lid %s -> panel %s"
        % ("closed" if closed else "open", "off" if closed else "on"),
        flush=True,
    )


def main():
    if len(sys.argv) != 2:
        print("usage: lid-blank-evdev.py /dev/input/eventN", file=sys.stderr)
        return 2
    dev = sys.argv[1]
    # struct input_event: struct timeval (two longs), u16 type, u16 code, s32 value
    fmt = "llHHi"
    size = struct.calcsize(fmt)
    try:
        fh = open(dev, "rb", buffering=0)
    except OSError as exc:
        print("lid-blank: cannot open %s: %s" % (dev, exc), file=sys.stderr)
        return 3
    with fh:
        while True:
            data = fh.read(size)
            if len(data) < size:
                return 1
            _sec, _usec, typ, code, val = struct.unpack(fmt, data)
            if typ == EV_SW and code == SW_LID:
                apply(val != 0)


if __name__ == "__main__":
    sys.exit(main())
