// swiftc -D WIRE_TEST Shared/Wire.swift Shared/SilenceSync.swift Tests/SilenceSyncTest.swift -o .build/sync-test
import Foundation

@main struct SyncTest {
    static func main() {
        let names = (0..<3).map { _ in UUID().uuidString }
        defer { for name in names { UserDefaults.standard.removePersistentDomain(forName: name) } }
        let stores = names.map { UserDefaults(suiteName: $0)! }
        stores[0].set(10, forKey: "silenceSeconds")
        let mac = SilenceSync(defaults: stores[0])
        let phone = SilenceSync(defaults: stores[1])
        let vision = SilenceSync(defaults: stores[2])
        let a = UUID().uuidString, b = UUID().uuidString
        func joinPhone() { phone.configure("mac", key: a, host: false) {true} }
        func wait(_ title: String, _ ok: () -> Bool) {
            let start = ProcessInfo.processInfo.systemUptime
            while !ok() {
                precondition(ProcessInfo.processInfo.systemUptime-start < 8,title)
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            print("PASS",title,Int((ProcessInfo.processInfo.systemUptime-start)*1000),"ms")
        }
        func all(_ s: Int) -> Bool { [mac,phone,vision].allSatisfy { $0.seconds == s } }
        mac.configure("phone", key: a, host: true) {true}
        mac.configure("vision", key: b, host: true) {true}
        wait("two encrypted listeners") { Wire.settingsPorts.count == 2 }
        joinPhone()
        vision.configure("mac", key: b, host: false) {true}
        wait("initial migration") { all(10) }
        phone.select(30)
        wait("phone to Mac and Vision Pro") { all(30) }
        let old = phone.encoded
        vision.select(20)
        wait("Vision Pro to Mac and phone") { all(20) }
        mac.select(10)
        wait("Mac to both") { all(10) }
        mac.receive(old, fromMac:false)
        mac.receive(Data("on".utf8),fromMac:false)
        mac.select(99)
        precondition(all(10))
        phone.close()
        phone.select(30)
        vision.select(20)
        wait("connected choice") { mac.seconds == 20 }
        joinPhone()
        wait("stale offline value cannot win") { all(20) }
        phone.close()
        mac.select(10)
        wait("Mac before offline edit") { vision.seconds == 10 }
        phone.select(30)
        joinPhone()
        wait("newer offline choice wins") { all(30) }
        let restored = SilenceSync(defaults: stores[0])
        precondition(restored.seconds == 30)
        restored.receive(old,fromMac:false)
        precondition(restored.seconds == 30)
        phone.select(20)
        vision.select(10)
        wait("concurrent edits converge") { all(10) }
        mac.close(); phone.close(); vision.close()
    }
}
