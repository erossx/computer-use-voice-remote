#!/bin/bash
set -euo pipefail
driver_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d /tmp/skydive-driver-tests.XXXXXX)"
trap 'rm -rf "$test_dir"' EXIT
bundle="$test_dir/SkydiveRemoteMic.driver"
mkdir -p "$bundle/Contents/MacOS"
cp "$driver_dir/Info.plist" "$bundle/Contents/Info.plist"
flags=(-std=c++17 -O2 -g -Wall -Wextra -Werror -mmacosx-version-min=13.0)
if [[ -n "${SANITIZE:-}" ]]; then
    flags+=(-fsanitize="$SANITIZE" -fno-omit-frame-pointer)
fi
xcrun clang++ "${flags[@]}" -bundle -framework CoreAudio -framework CoreFoundation \
    "$driver_dir/SkydiveRemoteMic.cpp" -o "$bundle/Contents/MacOS/SkydiveRemoteMic"
xcrun clang++ "${flags[@]}" -framework CoreAudio -framework CoreFoundation \
    "$driver_dir/Tests/HostTests.cpp" -o "$test_dir/host-tests"
"$test_dir/host-tests" "$bundle"
