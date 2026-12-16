#!/bin/bash
set -euo pipefail
# Keep generator behavior identical across validation and CodeQL runners.
tools=$(mktemp -d "${RUNNER_TEMP:-/tmp}/airo-xcodegen.XXXXXXXX")
trap 'rm -rf "$tools"' EXIT
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 3 \
  https://github.com/yonaskolb/XcodeGen/releases/download/2.49.1/xcodegen.zip -o "$tools/generator.zip"
(cd "$tools" && echo '85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b  generator.zip' | shasum -a 256 -c -)
unzip -q "$tools/generator.zip" -d "$tools"
"$tools/xcodegen/bin/xcodegen" generate
