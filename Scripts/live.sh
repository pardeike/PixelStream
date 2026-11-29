#!/bin/sh
# Starts the host and opens the receiver app on an iPhone with the session key.
#
#   Scripts/live.sh [SOURCE] [KBPS] [DEVICE] [-- extra host options]
#
# SOURCE is sim:WORKLOAD or display:N (default display:0). The host measures the path and paces by it.
# KBPS above zero puts an emulated bottleneck of that rate in front of the socket.
# DEVICE is the iPhone's identifier. Without it the script takes the one iPhone that is connected by cable.
# Add --input after -- to let the phone control the Mac. --input-log prints the phone's input events instead.
# PIXELSTREAM_APP_ARGS adds launch arguments for the app, such as "-pointerMode direct" or "-keyboard". Stop with Control-C.
#
# The app must be on the phone. Scripts/test-input.sh installs it, or build ReceiverApp with Xcode.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
source_name=display:0
kbps=0
device=
position=0
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    position=$((position + 1))
    case $position in
        1) source_name=$1 ;;
        2) kbps=$1 ;;
        3) device=$1 ;;
        *) echo "usage: live.sh [SOURCE] [KBPS] [DEVICE] [-- extra host options]"; exit 2 ;;
    esac
    shift
done
[ "${1:-}" = "--" ] && shift
. "$root/Scripts/device.sh"
mkdir -p "$root/.build/Logs"
swift build --package-path "$root" -c release > "$root/.build/Logs/live-build.log" 2>&1 || { echo "failed: build"; echo "log: $root/.build/Logs/live-build.log"; exit 1; }
key=$(python3 -c "import secrets; print(secrets.token_hex(32))")
address=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1)
reduction=1
udp=YES
case " $* " in *" --transport tcp "*) udp=NO ;; esac
case "$source_name" in display:*) reduction=2 ;; esac
(sleep 3; xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle" -- \
    -host "$address" -port 7447 -key "$key" -udp "$udp" -autoconnect ${PIXELSTREAM_APP_ARGS:-} > "$root/.build/Logs/live-launch.log" 2>&1 || echo "The receiver app did not start. See $root/.build/Logs/live-launch.log") &
exec "$root/.build/release/pixelstream-lab" host --source "$source_name" --reduction "$reduction" --kbps "$kbps" --delay 0 --key "$key" "$@"
