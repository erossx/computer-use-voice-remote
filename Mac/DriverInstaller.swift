import Foundation

enum DriverInstaller {
    static let name = "SkydiveRemoteMic.driver"
    static let path = "/Library/Audio/Plug-Ins/HAL/" + name
    static var onDisk:Bool { FileManager.default.fileExists(atPath:path) }
    static var needsUpdate:Bool {
        guard onDisk else {return false}
        let plist=URL(fileURLWithPath:path).appendingPathComponent("Contents/Info.plist")
        guard let data=try? Data(contentsOf:plist),
              let dict=try? PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any]
            else {return false}
        return ["1","2","3","4"].contains(dict["CFBundleVersion"] as? String ?? "")
    }
    enum Failure:Error { case missing, denied }

    // Use fixed destinations, copy only the three expected files into a private
    // root-owned directory and verify the staged bundle before publishing it.
    static let script = #"""
    on run argv
        set src to quoted form of (item 1 of argv)
        set cmd to "set -eu
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    src=" & src & "
    base=/Library/Audio/Plug-Ins/HAL
    dest=$base/SkydiveRemoteMic.driver
    test ! -L \"$dest\" || exit 17
    verify() {
        codesign --verify --strict --all-architectures -R='anchor apple generic and identifier \"com.leeslab.skydiveRemote.driver\" and certificate leaf[subject.OU] = \"HMYZQC543K\"' \"$1\"
    }
    if test -e \"$dest\"; then
        verify \"$dest\"
        case \"$(plutil -extract CFBundleVersion raw \"$dest/Contents/Info.plist\")\" in 1|2|3|4) ;; *) exit 17 ;; esac
    fi
    tmp=$(mktemp -d \"$base/.skydive.XXXXXXXX\")
    trap 'rm -rf \"$tmp\"' EXIT
    stage=$tmp/SkydiveRemoteMic.driver
    install -d -m 755 \"$stage\" \"$stage/Contents\" \"$stage/Contents/MacOS\" \"$stage/Contents/_CodeSignature\"
    install -m 644 \"$src/Info.plist\" \"$stage/Contents/Info.plist\"
    install -m 644 \"$src/_CodeSignature/CodeResources\" \"$stage/Contents/_CodeSignature/CodeResources\"
    install -m 755 \"$src/MacOS/SkydiveRemoteMic\" \"$stage/Contents/MacOS/SkydiveRemoteMic\"
    verify \"$stage\"
    test \"$(plutil -extract CFBundleVersion raw \"$stage/Contents/Info.plist\")\" = 5
    if test -e \"$dest\"; then
        mv \"$dest\" \"$tmp/previous\"
        if ! mv \"$stage\" \"$dest\"; then
            trap - EXIT
            mv \"$tmp/previous\" \"$dest\"
            exit 18
        fi
    else
        mv -n \"$stage\" \"$dest\"
    fi
    test ! -e \"$stage\""
        do shell script cmd with prompt (item 2 of argv) with administrator privileges
    end run
    """#

    static func install() async throws {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(name),
              FileManager.default.fileExists(atPath:url.path) else { throw Failure.missing }
        try await Task.detached {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
            proc.arguments = ["-e",script,url.appendingPathComponent("Contents").path,NSLocalizedString("Airo Mic을 Mac의 가상 마이크로 등록합니다.",comment:"")]
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, onDisk else { throw Failure.denied }
        }.value
    }
}
