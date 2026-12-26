import SwiftUI

struct HistoryView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var engine: RecordingEngine
    @State private var items: [SharedStore.HistoryItem] = []
    @State private var copiedID: String?
    @State private var confirmsClear = false

    private var days: [(day: Date, items: [SharedStore.HistoryItem])] {
        Dictionary(grouping: items) { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: $0.date)) }
            .map { (day: $0.key, items: $0.value) }
            .sorted { $0.day > $1.day }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(days, id: \.day) { group in
                    Section(title(of: group.day)) {
                        ForEach(group.items) { row($0) }
                    }
                }
            }
            .overlay {
                if items.isEmpty {
                    ContentUnavailableView("還沒有紀錄", systemImage: "clock",
                                           description: Text("說過的話會留在這支手機裡，最多 200 筆。"))
                }
            }
            .navigationTitle("歷史")
            .toolbar {
                if !items.isEmpty {
                    Button("清除", role: .destructive) { confirmsClear = true }
                        .confirmationDialog("清除全部 \(items.count) 筆紀錄？", isPresented: $confirmsClear,
                                            titleVisibility: .visible) {
                            Button("全部清除", role: .destructive) {
                                SharedStore.clearHistory()
                                withAnimation { items = [] }
                            }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("清除後沒辦法復原。")
                        }
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: scenePhase) { _, new in if new == .active { reload() } }
        .onChange(of: engine.state.phase) { reload() }
        .sensoryFeedback(.success, trigger: copiedID) { _, new in new != nil }
    }

    private func reload() {
        SharedStore.recoverDrafts()
        items = SharedStore.loadHistory()
    }

    private func title(of day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "今天" }
        if Calendar.current.isDateInYesterday(day) { return "昨天" }
        return day.formatted(.dateTime.month().day().weekday())
    }

    private func row(_ item: SharedStore.HistoryItem) -> some View {
        let text = item.refined.isEmpty ? item.transcript : item.refined
        let copied = copiedID == item.id
        return Button {
            UIPasteboard.general.string = text
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { copiedID = item.id }
            Task {
                try? await Task.sleep(for: .seconds(1.6))
                if copiedID == item.id { withAnimation { copiedID = nil } }
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(Date(timeIntervalSince1970: item.date), format: .dateTime.hour().minute())
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Label(copied ? "已複製" : "複製", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .labelStyle(CopyLabelStyle(showsTitle: copied))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(copied ? AnyShapeStyle(Color.seal) : AnyShapeStyle(.secondary))
                }
                Text(text).foregroundStyle(.primary)
                if item.refined != item.transcript {
                    Text(item.transcript).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("點兩下複製")
    }
}

private struct CopyLabelStyle: LabelStyle {
    let showsTitle: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.contentTransition(.symbolEffect(.replace))
            if showsTitle { configuration.title.transition(.opacity) }
        }
    }
}
