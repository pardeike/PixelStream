#!/bin/sh
# Routine workflow of the PixelStream package: build the release products and run the tests.
# Prints exactly "ok" on success. On failure it names the failed step and the full log.
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
log_dir="$root/.build/Logs"
mkdir -p "$log_dir"
log="$log_dir/check.log"
: > "$log"

step() {
    name=$1
    shift
    if ! "$@" >> "$log" 2>&1; then
        echo "failed: $name"
        grep -E "error|failed|Fatal" "$log" | tail -12
        echo "log: $log"
        exit 1
    fi
}

step "build" swift build --package-path "$root" -c release
step "tests" swift test --package-path "$root"
echo ok
