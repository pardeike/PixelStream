#!/bin/sh
# Tests the receiver app's input on an unlocked iPhone that is connected by cable. It builds and installs the app first.
#
#   Scripts/test-input.sh [DEVICE]
#
# A UI test makes the gestures and presses the keys. The host streams a simulated desktop and logs the input events it receives.
# Nothing reaches the real desktop. Prints `ok` when every event arrived as expected.
# Needs XcodeGen and your signing team in ReceiverApp/Local.xcconfig. The phone may ask for its passcode once to allow UI automation.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
device=${1:-}
. "$root/Scripts/device.sh"
logs="$root/.build/Logs"
mkdir -p "$logs"
fail() { echo "failed: $1"; [ -z "${2:-}" ] || sed 's/^/  /' "$2" | head -20; echo "log: $3"; exit 1; }
swift build --package-path "$root" -c release > "$logs/input-build.log" 2>&1 || fail build "" "$logs/input-build.log"
(cd "$root/ReceiverApp" && xcodegen generate) > "$logs/input-project.log" 2>&1 || fail "project generation" "" "$logs/input-project.log"
key=$(python3 -c "import secrets; print(secrets.token_hex(32))")
address=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1)
"$root/.build/release/pixelstream-lab" host --source sim:idle --input-log --key "$key" --seconds 1800 > "$logs/input-host.log" 2>&1 &
host=$!
trap 'kill $host 2>/dev/null' EXIT INT TERM
xcode() {
    action=$1
    shift
    TEST_RUNNER_PIXELSTREAM_HOST="$address" TEST_RUNNER_PIXELSTREAM_KEY="$key" xcodebuild "$action" -project "$root/ReceiverApp/PixelStreamReceiver.xcodeproj" \
        -scheme PixelStreamReceiver -destination "id=$device" -derivedDataPath "$root/.build/ReceiverDerived" -allowProvisioningUpdates "$@"
}
xcode build-for-testing > "$logs/input-app-build.log" 2>&1 || fail "app build" "" "$logs/input-app-build.log"
# The tests open the installed app by its bundle identifier.
xcrun devicectl device install app --device "$device" "$root/.build/ReceiverDerived/Build/Products/Release-iphoneos/PixelStreamReceiver.app" > "$logs/input-install.log" 2>&1 \
    || fail "app installation" "" "$logs/input-install.log"
xcode test-without-building ${ONLY:+-only-testing:PixelStreamReceiverUITests/InputUITests/$ONLY} > "$logs/input-uitest.log" 2>&1 || {
    grep -E "error:|XCTAssert|encountered an error" "$logs/input-uitest.log" | sort -u | head -12 > "$logs/input-uitest.summary"
    fail "UI test" "$logs/input-uitest.summary" "$logs/input-uitest.log"
}
[ -n "${ONLY:-}" ] && { grep "event: input" "$logs/input-host.log" | sed 's/event: input //'; exit 0; }
python3 "$root/Scripts/check-input-log.py" "$logs/input-host.log" > "$logs/input-check.log" 2>&1 || fail "input events" "$logs/input-check.log" "$logs/input-host.log"
echo ok
