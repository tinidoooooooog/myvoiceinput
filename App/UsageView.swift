import SwiftUI

/// 用量與費用。數字來自 UsageStore，金額是 App 自己推算的，不是帳單。
struct UsageView: View {
    /// 截圖用：長畫面分段拍，一次只放一段。
    enum Part: CaseIterable { case summary, details, models, rates, clear }
    private let parts: [Part]
    init(parts: [Part] = Part.allCases) { self.parts = parts }

    enum Period: String, CaseIterable {
        case today = "今天", month = "本月", all = "累計"
        var component: Calendar.Component? {
            switch self {
            case .today: return .day
            case .month: return .month
            case .all: return nil
            }
        }
    }

    @EnvironmentObject private var engine: RecordingEngine
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var reports: [Period: UsageStore.Report] = [:]
    @State private var since: Date?
    @State private var period = Period.month
    @State private var rate = Settings.usdToTWD
    @State private var rateText = UsageView.plain(Settings.usdToTWD)
    @State private var confirmsClear = false
    @FocusState private var editingRate: Bool

    var body: some View {
        Form {
            if parts.contains(.summary) { summary }
            if parts.contains(.details) { details }
            if parts.contains(.models) { models }
            if parts.contains(.rates) { rates }
            if parts.contains(.clear) { clear }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("用量與費用")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { editingRate = false }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: scenePhase) { _, new in if new == .active { reload() } }
        .onChange(of: engine.state.phase) { reload() }
    }

    private func report(_ period: Period) -> UsageStore.Report { reports[period] ?? UsageStore.Report() }

    private func reload() {
        for period in Period.allCases { reports[period] = UsageStore.shared.report(period.component) }
        since = UsageStore.shared.firstDate
    }

    // MARK: - 摘要

    private var summary: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("本月").font(.headline)
                Text(Money.twd(report(.month).usd, rate: rate))
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .monospacedDigit().minimumScaleFactor(0.6).lineLimit(1)
                Text(Money.usd(report(.month).usd)).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            amountRow("今天", usd: report(.today).usd)
            amountRow("累計", usd: report(.all).usd)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let since {
                    Text("從 \(since.formatted(.dateTime.year().month().day())) 開始計算。")
                } else {
                    Text("還沒有紀錄。更新後說的話才會開始計算。")
                }
                Text("這是 App 依用量推算的金額，實際以阿里雲帳單為準。")
                if report(.all).unpriced > 0 {
                    Text("有 \(report(.all).unpriced) 次用了沒有單價的模型，沒算進金額。")
                }
            }
        }
    }

    // MARK: - 明細

    private var details: some View {
        let shown = report(period)
        return Section("明細") {
            Picker("期間", selection: $period) {
                ForEach(Period.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            kindRow("語音辨識", .asr, in: shown)
            kindRow("文字整理", .refine, in: shown)
            LabeledContent("說了", value: "\(shown.sentences.formatted()) 句")
            LabeledContent("錄音", value: Self.duration(shown.seconds))
        }
    }

    @ViewBuilder private var models: some View {
        let shown = report(period)
        if !shown.lines.isEmpty {
            Section {
                ForEach(shown.lines) { modelRow($0) }
            } header: {
                Text("各模型用量")
            } footer: {
                Text(shown.estimated > 0
                     ? "其中 \(shown.estimated) 次沒收到阿里雲回傳的用量，是估算的。其餘是實際用量。"
                     : "都是阿里雲回傳的實際用量。")
            }
        }
    }

    private func kindRow(_ title: String, _ kind: UsageStore.Kind, in report: UsageStore.Report) -> some View {
        let lines = report.lines.filter { $0.kind == kind }
        let unknown = !lines.isEmpty && lines.allSatisfy { $0.unpriced == $0.calls }
        return Group {
            if unknown { LabeledContent(title, value: "沒有單價") } else { amountRow(title, usd: report.usd(kind)) }
        }
    }

    private func modelRow(_ line: UsageStore.Line) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(line.model).font(.subheadline)
            Text("\(line.calls.formatted()) 次，輸入 \(line.input.formatted())、輸出 \(line.output.formatted()) token")
                .font(.footnote).foregroundStyle(.secondary)
            Text(line.unpriced == line.calls ? "沒有單價" : Money.twd(line.usd, rate: rate) + "，" + Money.usd(line.usd))
                .font(.footnote).foregroundStyle(.secondary)
            if line.estimated > 0 {
                Text("含 \(line.estimated.formatted()) 次估算").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func amountRow(_ title: String, usd: Double) -> some View {
        LabeledContent(title) {
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 1) {
                Text(Money.twd(usd, rate: rate)).foregroundStyle(Color.primary)
                Text(Money.usd(usd)).font(.footnote)
            }
            .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - 匯率、單價、清除

    @ViewBuilder private var rates: some View {
        Section {
            LabeledContent("1 美元換新台幣") {
                TextField("匯率", text: $rateText)
                    .keyboardType(.decimalPad).multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                    .focused($editingRate)
                    .onChange(of: rateText) { _, new in
                        guard let value = Self.number(new) else { return }
                        rate = value
                        Settings.usdToTWD = value
                    }
                    .onChange(of: editingRate) { _, editing in
                        if !editing { rateText = Self.plain(rate) }   // 清空或打錯就回到原本的數字
                    }
            }
            if rate != Settings.defaultUSDToTWD {
                Button("改回預設的 \(Self.plain(Settings.defaultUSDToTWD))") { rateText = Self.plain(Settings.defaultUSDToTWD) }
            }
        } header: {
            Text("匯率")
        } footer: {
            Text("固定數字，不是即時匯率，點一下可以改。改了以後，上面的台幣金額會一起換算。")
        }
        Section {
            ForEach(Pricing.table[Settings.region] ?? [], id: \.model) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.model).font(.subheadline)
                    Text("輸入 US$\(Self.price(item.price.input))、輸出 US$\(Self.price(item.price.output))")
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("\(Settings.region.rawValue)單價，每百萬 token")
        } footer: {
            Text("\(Pricing.checkedOn) 查自阿里雲官網。金額不含免費額度、折扣和稅，也不含同一把 API Key 在其他地方的花費。")
        }
    }

    private var clear: some View {
        Section {
            Button("清除統計", role: .destructive) { confirmsClear = true }
                .disabled(since == nil)
                .confirmationDialog("清除用量與費用統計？", isPresented: $confirmsClear, titleVisibility: .visible) {
                    Button("清除統計", role: .destructive) {
                        UsageStore.shared.clear()
                        reload()
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("會從零開始計算，清除後沒辦法復原。歷史紀錄不受影響。")
                }
        } footer: {
            Text("統計只存在這支手機，只有數字、模型名稱和時間，沒有你說的內容。清除歷史紀錄不會動到這裡。")
        }
    }

    private static func plain(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...4)).grouping(.never))
    }

    private static func price(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2...3)))
    }

    private static func number(_ text: String) -> Double? {
        guard let value = Double(text.replacingOccurrences(of: ",", with: ".")), value > 0, value < 10000 else { return nil }
        return value
    }

    private static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return total < 60 ? "\(total) 秒" : "\((total / 60).formatted()) 分 \(total % 60) 秒"
    }
}

/// 設定頁的入口，直接看得到本月花費。
struct UsageLink: View {
    @EnvironmentObject private var engine: RecordingEngine
    @Environment(\.scenePhase) private var scenePhase
    @State private var month = 0.0

    var body: some View {
        NavigationLink {
            UsageView()
        } label: {
            LabeledContent("用量與費用", value: "本月 " + Money.twd(month))
        }
        .onAppear(perform: reload)
        .onChange(of: scenePhase) { _, new in if new == .active { reload() } }
        .onChange(of: engine.state.phase) { reload() }
    }

    private func reload() { month = UsageStore.shared.report(.month).usd }
}
