import SwiftUI

struct SilencePicker: View {
    @ObservedObject var sync: SilenceSync

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("무음 자동 중단").font(.subheadline.weight(.medium))
            Picker("무음 자동 중단", selection: Binding(get: { sync.seconds }, set: sync.select)) {
                Text("10초").tag(10)
                Text("20초").tag(20)
                Text("30초").tag(30)
            }.labelsHidden().pickerStyle(.segmented)
            Text("마지막으로 선택한 시간이 연결된 모든 기기에 적용됩니다. 무음이 지속되면 마이크와 작업을 모두 중단합니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
