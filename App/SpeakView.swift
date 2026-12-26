import SwiftUI

struct SpeakView: View {
    @EnvironmentObject private var engine: RecordingEngine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Binding var tab: AppTab
    @Binding var cameFromKeyboard: Bool

    @State private var hasKey = !Settings.asrKey.isEmpty
    @State private var keyboardReady = Shared.defaults.bool(forKey: Shared.Key.keyboardReady)
    @State private var keyboardRecording = Settings.keyboardRecording
    @State private var showsKeyboardGuide = false
    @State private var stampedSession = ""
    @State private var copied = false

    private var micReady: Bool { engine.micPermission == .granted }
    private var stepsLeft: Int { [micReady, hasKey, keyboardReady].filter { !$0 }.count }
    private var phase: DictationState.Phase { engine.state.phase }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if cameFromKeyboard, engine.standbyOn { returnCard }
                    if stepsLeft > 0 { setupCard }
                    standbyCard
                    if hasText { resultCard }
                    if phase == .error { errorCard }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.84), value: phase)
                .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.84), value: engine.standbyOn)
            }
            .navigationTitle("免拍字")
            .safeAreaInset(edge: .bottom, spacing: 0) { dock }
            .sheet(isPresented: $showsKeyboardGuide) { KeyboardGuide() }
        }
        .onAppear(perform: refresh)
        .onChange(of: scenePhase) { _, new in
            if new == .active { refresh() } else if new == .background { cameFromKeyboard = false }
        }
        .onChange(of: phase) { copied = false }
        .task(id: finishedSession) {
            guard let finishedSession else { return }
            try? await Task.sleep(for: .seconds(1.1))
            if !Task.isCancelled { stampedSession = finishedSession }
        }
        .sensoryFeedback(.success, trigger: finishedSession) { _, new in new != nil }
        .sensoryFeedback(.impact, trigger: engine.isRecording)
    }

    /// 剛完成的那一次；蓋完印就不再顯示。
    private var finishedSession: String? {
        phase == .refined || (phase == .transcript && !Settings.refineEnabled) ? engine.state.sessionID : nil
    }

    private func refresh() {
        engine.refreshPermission()
        hasKey = !Settings.asrKey.isEmpty
        keyboardReady = Shared.defaults.bool(forKey: Shared.Key.keyboardReady)
        keyboardRecording = Settings.keyboardRecording
    }

    // MARK: - 卡片

    private var returnCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.seal).font(.title2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("待命已開啟").font(.headline)
                Text("點左上角回到剛才的 App，就能開始說話。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .modifier(Card())
        .accessibilityElement(children: .combine)
        .transition(.scale(scale: 0.94).combined(with: .opacity))
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("開始前還差 \(stepsLeft) 步").font(.headline).padding(.bottom, 6)
            SetupRow(title: "允許使用麥克風", done: micReady) {
                if engine.micPermission == .denied { openSystemSettings() } else { engine.requestPermission() }
            }
            Divider()
            SetupRow(title: "填入 API Key", done: hasKey) { tab = .settings }
            Divider()
            SetupRow(title: "加入免拍字鍵盤", done: keyboardReady) { showsKeyboardGuide = true }
        }
        .modifier(Card())
    }

    private var standbyCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { engine.standbyOn }, set: { engine.setStandby($0) })) {
                Text("鍵盤待命").font(.headline)
            }
            .tint(.green)
            Text(standbyNote)
                .font(.subheadline).foregroundStyle(.secondary)
            if engine.standbyOn, engine.noiseReductionOn || engine.noiseReductionFailed {
                Text(engine.noiseReductionOn ? "降噪已開啟。" : "降噪沒開成功，現在用一般收音。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .modifier(Card())
    }

    private var standbyNote: String {
        if engine.standbyOn {
            return "可以到其他 App 用免拍字鍵盤說話了。橘色麥克風燈會亮著，沒按下麥克風時的聲音不會存、也不會送出。"
        }
        return keyboardRecording
            ? "鍵盤現在可以直接說話，平常不用開。鍵盤收不到聲音時再打開。"
            : "打開後，才能在其他 App 用免拍字鍵盤說話。"
    }

    private var hasText: Bool {
        phase != .idle && !(engine.state.partialText + engine.state.transcript).isEmpty
    }

    private var resultCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                if phase == .refined {
                    RefinedText(transcript: engine.state.transcript, refined: engine.state.refinedText)
                        .id(engine.state.sessionID)
                } else {
                    Text(engine.state.transcript.isEmpty ? engine.state.partialText : engine.state.transcript)
                        .foregroundStyle(engine.state.transcript.isEmpty ? .secondary : .primary)
                }
            }
            .font(.title3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)

            if !engine.state.transcript.isEmpty, phase != .refining {
                Button(action: copy) {
                    Label(isCopied ? "已複製" : "複製", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                        .frame(minHeight: 44)
                }
                .font(.subheadline.weight(.semibold))
                DisclosureGroup("對照逐字稿與速度") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(engine.state.transcript)
                        Text(timing).monospacedDigit()
                        if !engine.state.asrModel.isEmpty { Text(modelNote) }
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                }
                .font(.subheadline)
            }
            if phase == .transcript, !engine.state.errorMessage.isEmpty {
                Text(engine.state.errorMessage).font(.footnote).foregroundStyle(.red)
            }
        }
        .modifier(Card())
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var errorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(engine.state.errorMessage, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            if engine.micPermission == .denied {
                Button("到「設定」允許麥克風", action: openSystemSettings).buttonStyle(InkButtonStyle())
            } else if !hasKey {
                Button("去填 API Key") { tab = .settings }.buttonStyle(InkButtonStyle())
            }
        }
        .font(.subheadline)
        .modifier(Card())
    }

    private var timing: String {
        let s = engine.state
        func seconds(_ t: TimeInterval) -> String { t > 0 ? String(format: "%.1f 秒", t - s.stopAt) : "—" }
        return "停止後 \(seconds(s.transcriptAt)) 出逐字稿，\(seconds(s.refinedAt)) 整理好"
    }

    private var modelNote: String {
        let used = engine.state.asrModel
        return engine.state.usedFallback ? "設定的模型沒接通，這次改用 \(used)" : "辨識模型：\(used)"
    }

    private var isCopied: Bool { copied || engine.autoCopied }

    private func copy() {
        UIPasteboard.general.string = engine.state.refinedText.isEmpty
            ? engine.state.transcript : engine.state.refinedText
        withAnimation { copied = true }
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    // MARK: - 麥克風

    private var orbMode: MicOrbView.Mode {
        if engine.isRecording { return .recording }
        if let finishedSession, finishedSession != stampedSession { return .done }
        switch phase {
        case .finalizing, .refining: return .processing
        default: return hasKey ? .idle : .disabled
        }
    }

    private var dockHint: String {
        switch orbMode {
        case .recording: return "再點一下結束"
        case .processing: return phase == .refining ? "整理中" : "聽寫中"
        case .done: return "整理好了"
        case .disabled: return "填好 API Key 就能開始"
        case .idle: return "點一下開始說話"
        }
    }

    private var dock: some View {
        VStack(spacing: 0) {
            MicOrb(mode: orbMode, level: { CGFloat(engine.level) }) {
                if engine.isRecording { engine.endDictation() } else { engine.beginDictation() }
            }
            .frame(height: 164)
            Text(dockHint)
                .font(.subheadline)
                .contentTransition(.opacity)
                .animation(.easeOut(duration: 0.2), value: dockHint)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                // 膠囊比圓矮，待命時提示字往上貼近
                .offset(y: engine.isRecording ? 8 : -38)
                .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.8), value: engine.isRecording)
        }
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(colors: [Color(uiColor: .systemBackground).opacity(0), Color(uiColor: .systemBackground)],
                           startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
        }
    }
}

/// 整理完成時先把被刪掉的字劃掉，再收成乾淨的版本，讓人看到它改了什麼。
struct RefinedText: View {
    let transcript: String
    let refined: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settled = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if settled || reduceMotion {
                Text(refined).transition(.opacity)
            } else {
                Text(Self.marked(from: transcript, to: refined)).transition(.opacity)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(refined)
        .task {
            try? await Task.sleep(for: .seconds(1.0))
            withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) { settled = true }
        }
    }

    static func marked(from old: String, to new: String) -> AttributedString {
        let a = Array(old), b = Array(new)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in b.difference(from: a) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result = AttributedString()
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, removed.contains(i) {
                var piece = AttributedString(String(a[i]))
                piece.foregroundColor = .secondary
                piece.strikethroughStyle = .single
                result += piece
                i += 1
            } else if j < b.count {
                result += AttributedString(String(b[j]))
                if !inserted.contains(j) { i += 1 }
                j += 1
            } else {
                break
            }
        }
        return result
    }
}

private struct SetupRow: View {
    let title: String
    let done: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(done ? AnyShapeStyle(Color.seal) : AnyShapeStyle(.secondary))
                    .font(.title3)
                    .contentTransition(.symbolEffect(.replace))
                Text(title).foregroundStyle(done ? .secondary : .primary)
                Spacer()
                if !done { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
            }
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(done)
        .accessibilityValue(done ? "已完成" : "還沒完成")
    }
}

struct Card: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

struct KeyboardGuide: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    step(1, "點下面的按鈕，打開「設定」")
                    step(2, "點「鍵盤」")
                    step(3, "打開「免拍字鍵盤」")
                    step(4, "打開「允許完整取用」")
                    step(5, "在任何輸入框長按地球鍵，切到免拍字鍵盤")
                } footer: {
                    Text("如果沒看到「鍵盤」，請到 設定 › 一般 › 鍵盤 › 鍵盤 › 新增鍵盤。\n\n完整取用讓鍵盤能收音，也能和免拍字 App 溝通。沒有它，鍵盤收不到你說的話。第一次切過去後，首頁這一步就會打勾。")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button("打開「設定」") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(InkButtonStyle())
                .padding(16)
            }
            .navigationTitle("加入免拍字鍵盤")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .tint(.ink)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        Label { Text(text) } icon: {
            Image(systemName: "\(n).circle.fill").foregroundStyle(Color.ink)
        }
        .accessibilityLabel("第 \(n) 步，\(text)")
    }
}
