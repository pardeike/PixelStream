#!/bin/sh
# Tests the viewer's input on an unlocked iPhone that is connected by cable. It builds and installs the receiver app first.
#
#   Scripts/test-input.sh [--ui] [DEVICE]
#
# The tests make gestures and press keys. The host streams a simulated desktop and logs the input events it receives.
# Nothing reaches the real desktop. Prints `ok` when every event arrived as expected.
#
# By default the tests run inside the app's process and hand touches and keys to the input surface. Nobody has to be at the phone.
# With --ui a UI test touches the screen instead. That also covers the way from the touch screen to the view, but iOS can ask for
# the phone's passcode before it lets a UI test start. See "Tests on the phone" in the README.
# Needs XcodeGen and your signing team in ReceiverApp/Local.xcconfig.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tests=PixelStreamReceiverTests/InputTests
if [ "${1:-}" = "--ui" ]; then
    tests=PixelStreamReceiverUITests/InputUITests
    shift
fi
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
# The UI tests open the installed app by its bundle identifier.
xcrun devicectl device install app --device "$device" "$root/.build/ReceiverDerived/Build/Products/Release-iphoneos/PixelStreamReceiver.app" > "$logs/input-install.log" 2>&1 \
    || fail "app installation" "" "$logs/input-install.log"
xcode test-without-building "-only-testing:$tests${ONLY:+/$ONLY}" > "$logs/input-test.log" 2>&1 || {
    grep -E "error:|XCTAssert|XCTUnwrap|encountered an error|The stream did not start" "$logs/input-test.log" | sort -u | head -12 > "$logs/input-test.summary"
    fail "test on the phone" "$logs/input-test.summary" "$logs/input-test.log"
}
[ -n "${ONLY:-}" ] && { grep "event: input" "$logs/input-host.log" | sed 's/event: input //'; exit 0; }
python3 "$root/Scripts/check-input-log.py" "$logs/input-host.log" > "$logs/input-check.log" 2>&1 || fail "input events" "$logs/input-check.log" "$logs/input-host.log"
echo ok
