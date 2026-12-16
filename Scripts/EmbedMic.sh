#!/bin/bash
set -euo pipefail
bundle="$TARGET_BUILD_DIR/$PLUGINS_FOLDER_PATH/SkydiveRemoteMic.driver"
mkdir -p "$bundle/Contents/MacOS"
cd "$SRCROOT/Driver"
cp Info.plist "$bundle/Contents/Info.plist"
xcrun --sdk macosx clang++ -std=c++17 -O2 -arch arm64 -arch x86_64 \
  -mmacosx-version-min=13.0 -bundle -framework CoreAudio -framework CoreFoundation \
  SkydiveRemoteMic.cpp -o "$bundle/Contents/MacOS/SkydiveRemoteMic"
timestamp=--timestamp=none
if [[ "${CONFIGURATION:-}" == Release && "${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}" == "Developer ID Application:"* ]]; then
  timestamp=--timestamp
fi
/usr/bin/codesign --force "$timestamp" --options runtime \
  --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
