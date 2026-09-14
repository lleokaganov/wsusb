#!/bin/bash
#
# android_stlink_reset.sh — reset an STM32 REMOTELY through an Android wsusb gate.
#
# A reset-UART (CH340 with its RTS pad soldered to the STM32 NRST pin) is plugged
# into the phone and shared by wsusb over the encrypted relay. This script does
# the whole remote flow with one command:
#   1. read the phone gate's invite from uid_uart.txt (next to this script);
#   2. bring up the usbws relay tunnel (reused if already running);
#   3. attach the phone's CH340 over USB/IP (skipped if already attached);
#   4. find the tunnelled (vhci-backed) /dev/ttyUSB — NOT any local UART;
#   5. pulse its RTS via linux_stlink_reset.sh → the STM32 resets.
#
# Usage:
#   android_stlink_reset.sh [--hold MS]     do a remote reset (default)
#   android_stlink_reset.sh stop            tear down (detach + kill tunnel)
#
# The invite is a public capability code (not a secret) — safe to keep in the
# file; edit uid_uart.txt if the phone re-issues it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
UID_FILE="$SCRIPT_DIR/uid_uart.txt"
RESET="$SCRIPT_DIR/linux_stlink_reset.sh"
USBWS="/home/opt/Claude/ws_usb_linux/target/release/usbws"
TUNNEL_LOG="/tmp/usbws_android_reset.log"
PORT=3240
CH340_ID="1a86:7523"
HOLD_MS=300

# ---- argument parsing ------------------------------------------------------
MODE=reset
while [ $# -gt 0 ]; do
	case "$1" in
		stop|down) MODE=stop; shift ;;
		--hold)    HOLD_MS="${2:?--hold needs a value}"; shift 2 ;;
		-h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*)         echo "unknown arg: $1" >&2; exit 2 ;;
	esac
done

tunnel_running() { ss -ltn 2>/dev/null | grep -q "127.0.0.1:$PORT "; }

# ---- teardown --------------------------------------------------------------
if [ "$MODE" = stop ]; then
	# Detach every imported port, then kill the tunnel.
	if usbip port 2>/dev/null | grep -qE '^Port'; then
		for p in $(usbip port 2>/dev/null | sed -n 's/^Port \([0-9]\+\):.*/\1/p'); do
			sudo usbip detach -p "$p" 2>/dev/null || true
		done
	fi
	# Kill our tunnel by matching its command line (exclude this shell's PID).
	me=$$
	for pid in $(pgrep -f "$USBWS tcp-listen $PORT" 2>/dev/null); do
		[ "$pid" = "$me" ] && continue
		kill "$pid" 2>/dev/null || true
	done
	echo "torn down (detached ports + killed tunnel)."
	exit 0
fi

# ---- read invite -----------------------------------------------------------
[ -f "$UID_FILE" ] || { echo "missing $UID_FILE — put the phone wsusb invite there" >&2; exit 1; }
INV="$(tr -d '[:space:]' < "$UID_FILE")"
[ -n "$INV" ] || { echo "$UID_FILE is empty" >&2; exit 1; }

# ---- ensure kernel side ----------------------------------------------------
sudo modprobe vhci-hcd 2>/dev/null || true

# ---- ensure tunnel ---------------------------------------------------------
# One usbws identity = one relay session, so never start a second tunnel if one
# is already listening — reuse it.
if ! tunnel_running; then
	echo "starting relay tunnel to phone…"
	setsid "$USBWS" tcp-listen "$PORT" --peer "$INV" >"$TUNNEL_LOG" 2>&1 &
	disown
	for _ in $(seq 1 20); do tunnel_running && break; sleep 0.3; done
	tunnel_running || { echo "tunnel failed to come up — see $TUNNEL_LOG" >&2; exit 1; }
fi

# Wait until the phone answers a device list over the tunnel.
for _ in $(seq 1 20); do
	sudo usbip list -r 127.0.0.1 >/dev/null 2>&1 && break
	sleep 0.5
done

# The tunnelled CH340 shows up as a vhci-backed /dev/ttyUSB. Key all liveness
# decisions off the real device node — NOT 'usbip port' text, which keeps
# listing a stale port after the relay connection drops (that lie was what made
# an earlier run try to open a dead node and fail with ENODEV).
find_vhci_tty() {
	local d dev path
	for d in /dev/ttyUSB*; do
		[ -e "$d" ] || continue
		dev="$(basename "$d")"
		path="$(readlink -f "/sys/class/tty/$dev/device" 2>/dev/null || true)"
		case "$path" in
			*vhci_hcd*) echo "$d"; return 0 ;;
		esac
	done
	return 1
}

detach_stale_ports() {
	local p
	for p in $(usbip port 2>/dev/null | sed -n 's/^Port \([0-9]\+\):.*/\1/p'); do
		sudo usbip detach -p "$p" 2>/dev/null || true
	done
}

# ---- ensure a LIVE tunnelled CH340 is attached -----------------------------
TTY="$(find_vhci_tty || true)"
if [ -z "$TTY" ]; then
	# No live node → clear any dead vhci ports left by a dropped connection,
	# then attach fresh. busid changes on re-plug, so resolve it each time.
	detach_stale_ports
	BUSID="$(sudo usbip list -r 127.0.0.1 2>/dev/null | awk -F: -v id="$CH340_ID" '$0 ~ id {gsub(/ /,"",$1); print $1; exit}')"
	[ -n "$BUSID" ] || { echo "phone is not exporting a CH340 ($CH340_ID) — is the reset-UART plugged into the phone and shared in wsusb?" >&2; exit 1; }
	echo "attaching CH340 busid $BUSID (allow the prompt on the phone if it appears)…"
	sudo usbip attach -r 127.0.0.1 -b "$BUSID"
	for _ in $(seq 1 20); do
		TTY="$(find_vhci_tty || true)"
		[ -n "$TTY" ] && break
		sleep 0.3
	done
fi
[ -n "$TTY" ] || { echo "no vhci-backed /dev/ttyUSB after attach — check 'usbip port' and dmesg" >&2; exit 1; }

# ---- pulse the reset -------------------------------------------------------
echo "remote reset via phone gate on $TTY (hold ${HOLD_MS} ms)…"
"$RESET" "$TTY" --hold "$HOLD_MS"
echo "done — the STM32 should have reset."
