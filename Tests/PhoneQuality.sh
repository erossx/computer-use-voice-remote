#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
work=$(mktemp -d /tmp/airo-quality.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
{ echo 'import AVFoundation'; sed -n '/^final class VoiceConverter/,$p' Phone/Mic.swift; } > "$work/VoiceConverter.swift"
xcrun swiftc "$work/VoiceConverter.swift" Tests/PhoneQuality.swift -o "$work/check"
"$work/check"
