#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
work=$(mktemp -d /tmp/voice-privacy.XXXXXX)
trap 'rm -rf "$work"' EXIT
xcrun swiftc Mac/Control.swift Mac/AudioGuard.swift Tests/AudioGuardPolicy.swift -o "$work/policy"
"$work/policy"
xcrun swiftc Mac/InputRecovery.swift Mac/Session.swift Tests/SessionPrivacy.swift -o "$work/session"
"$work/session"
xcrun swiftc -typecheck Mac/{Control,InputRecovery,Session,AudioGuard,Sink,AirInput}.swift
