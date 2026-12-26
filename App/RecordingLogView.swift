import SwiftUI

/// 鍵盤直接錄音最近的檢查紀錄。鍵盤說不了話時，看這裡就知道卡在哪一段。
struct RecordingLogView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var logs = RecordingLog.all

    var body: some View {
        List {
            Section {
                ForEach(logs) { log in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(log.title).font(.body.weight(.medium))
                        Text(log.note).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                        Text(Date(timeIntervalSince1970: log.at), format: .dateTime.month().day().hour().minute())
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                }
            } footer: {
                if !logs.isEmpty { Text("只存在這支手機，不會上傳，也沒有你說的話。最多留 20 筆。") }
            }
        }
        .overlay {
            if logs.isEmpty {
                ContentUnavailableView("還沒有紀錄", systemImage: "waveform",
                                       description: Text("用鍵盤直接錄音後，這裡會顯示有沒有成功、卡在哪裡。"))
            }
        }
        .navigationTitle("鍵盤錄音紀錄")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !logs.isEmpty {
                Button("清除") { RecordingLog.clear(); logs = [] }
            }
        }
        .onChange(of: scenePhase) { logs = RecordingLog.all }
        .onAppear { logs = RecordingLog.all }
    }
}
