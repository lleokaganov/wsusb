#!/bin/bash
#
# linux_stlink_reset.sh — pulse an STM32 NRST line via a USB-UART's RTS pin.
#
# Context: cheap "ST-Link/V2" clones do not route their NRST pin to a header,
# so `st-flash --connect-under-reset` cannot recover a chip whose firmware has
# reconfigured the SWD pins (PA13/PA14) or entered a low-power mode. The fix is
# an EXTERNAL reset: solder the UART dongle's RTS pad to the STM32 NRST pin and
# drive it from software. This script does exactly that pulse.
#
# Why RTS: on a USB-UART bridge (CH340/CP2102/FTDI/PL2303) RTS is an OUTPUT the
# host can toggle; CTS is an INPUT and cannot drive anything. Asserting RTS pulls
# the physical pin LOW, which matches NRST's active-low reset. Releasing RTS lets
# the internal pull-up bring NRST HIGH again and the core runs.
#
# Works locally OR over the wsusb relay: when the UART is passed through by USB/IP
# (vhci), /dev/ttyUSB* on this machine is a real tty with real modem lines, so the
# RTS toggle travels as a control transfer through the relay to the phone's
# physical UART chip and out its RTS pad. (A raw PTY has no modem lines — that is
# why full USB passthrough, not serial-PTY tunnelling, is required here.)
#
# Usage:
#   linux_stlink_reset.sh [DEVICE] [--hold MS] [--line RTS|DTR] [--invert]
#
#   DEVICE      Serial port (e.g. /dev/ttyUSB0). Auto-detected if omitted.
#   --hold MS   Reset-assert duration in milliseconds (default 120).
#   --line X    Modem line to use: RTS (default) or DTR (both are outputs).
#   --invert    Invert polarity (use if you wired NRST through an inverting
#               transistor, i.e. asserting the line should release reset).
#
# Exit status: 0 on a completed pulse, non-zero on error.

set -euo pipefail

HOLD_MS=120
LINE=RTS
INVERT=0
DEVICE=""

# --- argument parsing -------------------------------------------------------
while [ $# -gt 0 ]; do
	case "$1" in
		--hold)   HOLD_MS="${2:?--hold needs a value}"; shift 2 ;;
		--line)   LINE="${2:?--line needs a value}"; shift 2 ;;
		--invert) INVERT=1; shift ;;
		-h|--help)
			sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
			exit 0 ;;
		-*)
			echo "unknown option: $1" >&2; exit 2 ;;
		*)
			DEVICE="$1"; shift ;;
	esac
done

LINE="$(echo "$LINE" | tr '[:lower:]' '[:upper:]')"
if [ "$LINE" != "RTS" ] && [ "$LINE" != "DTR" ]; then
	echo "--line must be RTS or DTR (got '$LINE')" >&2
	exit 2
fi

# --- auto-detect the UART ---------------------------------------------------
# Known USB-UART vendor IDs (matches the app's res/xml/device_filter.xml).
# ST-Link's own VID 0483 is EXCLUDED so we never grab the programmer by mistake.
UART_VIDS="1a86 10c4 0403 067b 2341 303a 1a86"
EXCLUDE_VIDS="0483"

vid_of() {
	# Print the lowercase 4-hex VID of a /dev/tty* node, or empty.
	udevadm info -q property --name="$1" 2>/dev/null \
		| sed -n 's/^ID_VENDOR_ID=//p' | head -1 | tr '[:upper:]' '[:lower:]'
}

if [ -z "$DEVICE" ]; then
	candidates=()
	# Prefer classic USB-serial nodes; include ACM for CDC UARTs.
	for pat in /dev/ttyUSB* /dev/ttyACM*; do
		for d in $pat; do
			[ -e "$d" ] || continue
			vid="$(vid_of "$d")"
			# Skip the ST-Link programmer if it ever exposes a tty (V2.1 VCP).
			case " $EXCLUDE_VIDS " in *" $vid "*) continue ;; esac
			# If we can read a VID, keep only known UART chips; if udev gives us
			# nothing (rare), keep the node as a fallback candidate anyway.
			if [ -n "$vid" ]; then
				case " $UART_VIDS " in
					*" $vid "*) candidates+=("$d") ;;
					*) : ;;  # unknown chip — ignore to stay safe
				esac
			else
				candidates+=("$d")
			fi
		done
	done

	count="${#candidates[@]}"
	if [ "$count" -eq 0 ]; then
		echo "No USB-UART found on /dev/ttyUSB* or /dev/ttyACM*." >&2
		echo "Plug the dongle in (or 'usbip attach' it over the relay) and retry," >&2
		echo "or pass the device explicitly: $0 /dev/ttyUSBx" >&2
		exit 1
	elif [ "$count" -gt 1 ]; then
		echo "Multiple UART candidates found — specify which one:" >&2
		for d in "${candidates[@]}"; do
			echo "  $d  (VID $(vid_of "$d"))" >&2
		done
		exit 1
	fi
	DEVICE="${candidates[0]}"
fi

if [ ! -e "$DEVICE" ]; then
	echo "Device not found: $DEVICE" >&2
	exit 1
fi

echo "Reset via $LINE on $DEVICE (hold ${HOLD_MS} ms, invert=${INVERT})" >&2

# --- do the pulse (pyserial handles the modem-line ioctls) ------------------
python3 - "$DEVICE" "$HOLD_MS" "$LINE" "$INVERT" <<'PY'
import sys, time
try:
    import serial
except ImportError:
    sys.stderr.write("pyserial not installed: pip install pyserial\n")
    sys.exit(3)

port, hold_ms, line, invert = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4] == "1"

# pyserial: setting .rts/.dtr True asserts the line, which on a USB-UART drives
# the physical pin LOW (active). NRST is active-low, so asserted == in-reset.
# --invert flips this for hardware that inverts the line via a transistor.
def hold_reset(ser, on):
    val = (not on) if invert else on
    if line == "RTS":
        ser.rts = val
    else:
        ser.dtr = val

try:
    # 1200 baud is irrelevant to modem-line control; kept low to avoid any
    # spurious data. Opening the port may momentarily assert the line — we drive
    # it deterministically right after.
    ser = serial.Serial(port, 1200, timeout=0.2)
except Exception as e:
    sys.stderr.write("could not open %s: %s\n" % (port, e))
    sys.exit(1)

try:
    hold_reset(ser, True)          # assert NRST low  -> chip held in reset
    time.sleep(hold_ms / 1000.0)
    hold_reset(ser, False)         # release NRST high -> chip runs
    # Small settle so the release actually flushes before we close.
    time.sleep(0.02)
finally:
    ser.close()

sys.stderr.write("reset pulse done\n")
PY
