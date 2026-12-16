import SwiftUI

struct MicrophoneSetup: View {
    @State private var ready = virtualMicID != 0
    @State private var busy = false
    @State private var message = ""
    @State private var pending = DriverInstaller.onDisk
    @State private var update=DriverInstaller.needsUpdate
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Label(localized(ready ? "Nimvoca Mic 준비됨" : "가상 마이크 설정"),
                  systemImage: !ready ? "mic.badge.plus":"checkmark.circle.fill")
                .font(.title3.bold())
            Text("Skydive는 Mac의 마이크 입력으로 음성을 받습니다. 가상 마이크가 AirPods이나 iPhone에서 보낸 소리를 Skydive에 전달합니다.")
                .fixedSize(horizontal:false,vertical:true)
            if !ready || update {
                if pending && !update {
                    Text("드라이버 파일이 있지만 Mac에서 아직 인식하지 못했습니다. Mac을 재시동한 뒤 다시 확인하세요.")
                } else {
                    Text("앱에 포함된 Nimvoca Mic을 설치하세요. 처음 한 번 관리자 승인이 필요하며 재시동이 필요할 수 있습니다.")
                    Button(localized(update ? "Nimvoca Mic 업데이트" : "Nimvoca Mic 설치")) {
                        busy=true
                        message=""
                        Task {
                            defer {busy=false;refresh()}
                            do {try await DriverInstaller.install()}
                            catch {message="설치를 취소했거나 등록하지 못했습니다. 관리자 권한과 앱 서명을 확인하세요."}
                        }
                    }.buttonStyle(.borderedProminent).disabled(busy)
                }
            } else {
                Text("말하기를 마치면 Mac의 원래 입력 장치로 돌아갑니다.").foregroundStyle(.secondary)
            }
            if busy { ProgressView().controlSize(.small) }
            if !message.isEmpty {Text(localized(message)).foregroundStyle(.secondary)}
        }.padding(24).frame(width:390).fixedSize(horizontal:false,vertical:true)
        .interactiveDismissDisabled(busy)
        .onReceive(Timer.publish(every:2,on:.main,in:.common).autoconnect()) { _ in refresh() }
    }
    private func refresh() {
        ready = virtualMicID != 0
        if update && !DriverInstaller.needsUpdate {message="드라이버 파일이 있지만 Mac에서 아직 인식하지 못했습니다. Mac을 재시동한 뒤 다시 확인하세요."}
        update=DriverInstaller.needsUpdate
        pending=DriverInstaller.onDisk
    }
}
