#!/bin/zsh
set -eu
cd "${0:A:h}/.."
mkdir -p .build
python3 - <<'PY'
from pathlib import Path
mac=Path('Mac/Bridge.swift').read_text().split('final class Delegate')[0].replace('PairStore()', 'macStore').replace('PairStore(service: "kr.leeslab.VoiceRemote.pairing.visionPro")','visionStore').replace('UserDefaults.standard','prefs')
phone=Path('Phone/Remote.swift').read_text().split('#if os(iOS)\n@main struct')[0].replace('#if os(iOS)', '#if true').replace('PairStore()', 'phoneStore').replace('import VisionKit','').replace('import AVFoundation','').replace('UIImpactFeedbackGenerator(style:.medium).impactOccurred()', 'fatalError("unexpected mic start")')
phone=phone[:phone.index('    func begin()')] + '    func begin(){fatalError("unexpected begin")}\n' + phone[phone.index('    func silence()'):]
phone=phone[:phone.index('    func setAirPods(')] + '    func setAirPods(_ on:Bool){precondition(!on)}\n    #endif\n' + phone[phone.index('    @Published var code'): ]
Path('.build/main.swift').write_text(mac+phone+'''
let label=UUID().uuidString
let visionStore=PairStore(service:label+".vision")
let macStore=PairStore(service:label+".mac"),phoneStore=PairStore(service:label+".phone")
let prefs=UserDefaults(suiteName:label)!
var macSessionUnlocked=true
func canControlSkydive()->Bool {true}
class HeadsetEnd {
 var ended:()->Void = {}
 var unavailable:()->Void = {}
 func start(_ input:Bool) {fatalError("unexpected input")}
 func stop(){}
}
class Headset {
 enum Failure:Error {case unavailable}
 var lost:()->Void = {}
 var mute:()->Void = {}
 var press:()->Void = {}
 var current=false
 func listening(_ on:Bool){precondition(!on)}
}
class Mic {
 func start(deliver:@escaping(Data,Float)->Void, failed:@escaping()->Void) throws {fatalError("unexpected mic")}
 func stop(){}
}
func airPodsInput()->UInt32? {nil}
class Session {
 var screenUnlocked=true
 let airInput=false
 enum Phase {case idle,live,stopping,routing}
 let phase = Phase.idle
 let direct=false
 func toggleDirect(){fatalError("unexpected direct toggle")}
 func cancelDirect(){}
 var report:(String)->Void={_ in}
 func receive(_ d:Data){precondition(d == Data("ping".utf8))}
 let outputGaps = 0
 func consumePeak()->Float {0}
 func tick(){}
 func stop(){}
}
func test() throws {
 defer {try? visionStore.delete();try? macStore.delete();try? phoneStore.delete();prefs.removePersistentDomain(forName:label)}
 var mac=Bridge(),phone=Remote()
 func wait(_ label:String,_ expected:()->Bool) throws {
  let limit=Date().addingTimeInterval(16)
  repeat {
   RunLoop.main.run(until:Date().addingTimeInterval(0.12))
   if expected() && !phone.live && !phone.wanted {print("PASS",label);fflush(stdout);return}
  }while Date()<limit
  print("FAIL",label,mac.link,phone.status); throw NSError(domain:"pairing",code:1)
 }
 func both()->Bool {mac.paired && phone.connected && phone.registered}
 try wait("local listener ready"){mac.wire.testPort != nil}
 let invitation=mac.code
 phone.code=invitation;phone.join()
 try wait("verification pending"){!mac.verification.isEmpty && phone.verification==mac.verification}
 mac.approve()
 precondition(!mac.paired && !phone.connected)
 phone.send("on")
 phone.confirm()
 try wait("peer approved"){mac.phoneApproved && !mac.paired}
 mac.approve()
 try wait("pair",both)
 try wait("negotiate discovery after approval"){mac.rotatesDiscovery}
 let macKey=try macStore.load(), phoneKey=try phoneStore.load()
 precondition(macKey?.legacy == false && macKey?.key==phoneKey?.key && phoneKey?.key != invitation && mac.code.isEmpty && phone.code.isEmpty)
 print("PASS invitation replaced with distinct saved credential")
 phone.suspend();phone.timer?.invalidate()
 try wait("background"){!mac.paired}
 phone=Remote()
 try wait("phone relaunch",both)
 mac.timer?.invalidate();mac.wire.close()
 try wait("network loss"){!phone.connected}
 mac=Bridge()
 try wait("Mac relaunch and retry",both)
 phone.disconnect()
 try wait("paused"){!mac.paired && phone.paused}
 phone.resume();phone.join()
 try wait("manual resume",both)
 phone.suspend()
 try wait("background 2"){!mac.paired}
 phone.resume()
 try wait("foreground",both)
 macSessionUnlocked=false
 mac.updateLock()
 try wait("lock revokes session"){!mac.paired && !phone.connected && !mac.session.screenUnlocked}
 macSessionUnlocked=true
 mac.updateLock()
 try wait("unlock and reauthenticate",both)
 phone.suspend()
 try wait("paused before profile switch"){!mac.paired}
 mac.selectProfile(.visionPro)
 let empty=try visionStore.load()==nil
 precondition(empty && !mac.registered && !mac.code.isEmpty && mac.code != invitation)
 mac.selectProfile(.iphone)
 precondition(mac.registered && mac.code.isEmpty)
 phone.resume()
 try wait("iPhone pairing survives switching to Vision Pro and back",both)
 let before=mac.code
 phone.forget();mac.reset()
 let deleted=try phoneStore.load()==nil
 try wait("unpair and rotate"){deleted && !mac.rotatesDiscovery && !phone.registered && !phone.connected && before != mac.code}
}
try test()
''')
PY
swiftc -D WIRE_TEST Shared/*.swift .build/main.swift -o .build/pairtest && .build/pairtest
