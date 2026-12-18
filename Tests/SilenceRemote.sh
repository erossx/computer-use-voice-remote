#!/bin/zsh
# Run Remote's real message handler and timer without microphones, pairing or network.
set -euo pipefail
cd "${0:A:h}/.."
work=$(mktemp -d /tmp/airo-quiet.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
for platform in iOS visionOS; do
python3 - "$platform" "$work/main.swift" <<'PY'
from pathlib import Path
import sys
s=Path("Phone/Remote.swift").read_text().split("#if os(iOS)\n@main struct")[0]
s=s.replace("import VisionKit","").replace("import AVFoundation","").replace("UIImpactFeedbackGenerator(style:.medium).impactOccurred()","")
s=s.replace("#if os(iOS)","#if "+str(sys.argv[1]=="iOS").lower()).replace("#if os(visionOS)","#if "+str(sys.argv[1]=="visionOS").lower())
s=s.replace("ProcessInfo.processInfo.systemUptime","clockNow")
s=s[:s.index("    func begin()")] + '    func begin(){fatalError()}\n' + s[s.index("    func silence()"):]
s=s[:s.index('    func setAirPods(')] + '    func setAirPods(_ on:Bool){fatalError()}\n' + s[s.index('    #else\n    private let armed'):]
Path(sys.argv[2]).write_text(s)
PY
cat >> "$work/main.swift" <<'SWIFT'
var clockNow = 0.0
class PairStore {
    func load() throws -> (key:String,legacy:Bool)? {nil}
    func save(_ key:String) throws {fatalError()}
    func delete() throws {fatalError()}
}
class Wire {
    var onConnected:(Bool)->Void = {_ in}
    var onState:(String)->Void = {_ in}
    var onMessage:(Data)->Void = {_ in}
    var onFailure:()->Void = {}
    var verificationCode="", pairingKey:String?
    var sent=[Data]()
    func send(_ d:Data){sent.append(d)}
    func close(){}
    func host(code:String, rotating:Bool) {fatalError()}
    func join(code:String){fatalError()}
}
class Headset {
    enum Failure:Error {case unavailable}
    var press:()->Void = {}, mute:()->Void = {}, lost:()->Void = {}
    var current=true
    func listening(_ value:Bool){}
}
class Mic {
    var deliver:((Data,Float)->Void)?
    func start(deliver:@escaping(Data,Float)->Void,failed:@escaping()->Void)throws{self.deliver=deliver}
    func stop(){deliver=nil}
}
let vision=CommandLine.arguments[1]=="visionOS"
for seconds in [10,20,30] {
    UserDefaults.standard.setVolatileDomain(["silenceSeconds":seconds], forName:UserDefaults.argumentDomain)
    let r=Remote()
    clockNow=0
    r.connected=true
    r.wanted=true
    r.wire.onMessage(Data("듣는 중".utf8))
    precondition(r.live)
    let packet=Data(count:1920)
    for i in 1...4 {
        clockNow=3+Double(i)*0.02
        r.mic.deliver!(packet,0.05)
    }
    precondition(r.wire.sent.count == 4 && r.wire.sent.allSatisfy { $0 == Data([1]) + packet })
    clockNow=Double(seconds)
    r.timer!.fire()
    precondition(r.live)
    clockNow+=3.09
    if seconds==20 {r.mic.deliver!(packet,0)} else {r.timer!.fire()}
    precondition(!r.live && !r.wanted && r.mic.deliver==nil && r.waitingForMac)
    r.timer!.fire()
    precondition(r.wire.sent.filter{$0==Data("cancel".utf8)}.count==1)
    r.timer!.invalidate()
    print("PASS",CommandLine.arguments[1],seconds,"stops microphone and sends cancel once")
}
SWIFT
xcrun swiftc Shared/SilenceTimeout.swift Shared/SilenceSync.swift "$work/main.swift" -o "$work/check"
"$work/check" "$platform"
done
