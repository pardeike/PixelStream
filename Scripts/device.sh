# Sourced by the scripts that drive the receiver app on an iPhone. It sets `device` and `bundle`.
#
# The device is the script's argument, else PIXELSTREAM_DEVICE, else the one iPhone or iPad that is connected by cable.
# The bundle identifier follows BUNDLE_PREFIX in ReceiverApp/Local.xcconfig, else in ReceiverApp/Config.xcconfig.
device=${device:-${PIXELSTREAM_DEVICE:-}}
if [ -z "$device" ]; then
    list=$(mktemp)
    xcrun devicectl list devices --json-output "$list" > /dev/null 2>&1 || true
    device=$(python3 - "$list" <<'PY'
import json, sys
try:
    devices = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception:
    devices = []
wired = [d["hardwareProperties"]["udid"] for d in devices
         if d.get("hardwareProperties", {}).get("platform") == "iOS"
         and d.get("connectionProperties", {}).get("transportType") == "wired"
         and d.get("connectionProperties", {}).get("tunnelState") == "connected"]
print(wired[0] if len(wired) == 1 else "")
PY
)
    rm -f "$list"
    if [ -z "$device" ]; then
        echo "failed: device selection"
        echo "Connect one iPhone by cable, or give its identifier as the argument or in PIXELSTREAM_DEVICE."
        exit 1
    fi
fi
prefix=$(cat "$root/ReceiverApp/Local.xcconfig" "$root/ReceiverApp/Config.xcconfig" 2>/dev/null | sed -n 's/^BUNDLE_PREFIX *= *//p' | head -1)
bundle="$prefix.pixelstream-receiver"
