import SwiftUI
import AVFoundation

@main
struct VoiceInputApp: App {
    @StateObject private var engine = RecordingEngine.shared

    var body: some Scene {
        WindowGroup {
            TabView {
                TestView()
                    .tabItem { Label("測試", systemImage: "mic.fill") }
                VocabularyView()
                    .tabItem { Label("詞彙表", systemImage: "text.book.closed") }
                HistoryView()
                    .tabItem { Label("歷史", systemImage: "clock.arrow.circlepath") }
                SettingsView()
                    .tabItem { Label("設定", systemImage: "gearshape") }
            }
            .environmentObject(engine)
            .onAppear { requestMicPermission() }
        }
    }

    private func requestMicPermission() {
        AVAudioApplication.requestRecordPermission { _ in }
    }
}

/// 大按鈕錄音測試頁：驗證 key、中文準確度與延遲
struct TestView: View {
    @EnvironmentObject var engine: RecordingEngine

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Toggle("鍵盤待命模式（背景錄音 session）", isOn: Binding(
                    get: { engine.standbyOn },
                    set: { engine.setStandby($0) }))
                Text("使用鍵盤語音輸入前必須開啟。開啟後橘色麥克風指示燈會常亮；不用時關掉省電。")
                    .font(.footnote).foregroundStyle(.secondary)

                Button {
                    if engine.isRecording { engine.endDictation() }
                    else { engine.beginDictation() }
                } label: {
                    Image(systemName: engine.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                        .font(.system(size: 96))
                        .foregroundStyle(engine.isRecording ? .red : .accentColor)
                }
                Text(engine.isRecording ? "錄音中，再按一次停止" : "按一下開始講話")
                    .foregroundStyle(.secondary)

                GroupBox("即時辨識") {
                    Text(engine.state.partialText.isEmpty ? "—" : engine.state.partialText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                GroupBox("逐字稿") {
                    Text(engine.state.transcript.isEmpty ? "—" : engine.state.transcript)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                GroupBox("整理版") {
                    Text(engine.state.refinedText.isEmpty ? "—" : engine.state.refinedText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if engine.state.stopAt > 0 {
                    latencyText
                }
                if !engine.state.errorMessage.isEmpty {
                    Text(engine.state.errorMessage)
                        .foregroundStyle(.red).font(.footnote)
                }
                Spacer()
            }
            .padding()
            .navigationTitle("語音輸入")
        }
    }

    private var latencyText: some View {
        let s = engine.state
        let tMs = s.transcriptAt > 0 ? Int((s.transcriptAt - s.stopAt) * 1000) : -1
        let rMs = s.refinedAt > 0 ? Int((s.refinedAt - s.stopAt) * 1000) : -1
        return Text("延遲：放開→逐字稿 \(tMs >= 0 ? "\(tMs) ms" : "—")，放開→整理版 \(rMs >= 0 ? "\(rMs) ms" : "—")")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

struct VocabularyView: View {
    @State private var words: [String] = SharedStore.vocabulary
    @State private var newWord = ""

    var body: some View {
        NavigationStack {
            VStack {
                HStack {
                    TextField("新增專有名詞（人名、產品名…）", text: $newWord)
                        .textFieldStyle(.roundedBorder)
                    Button("加入") {
                        let w = newWord.trimmingCharacters(in: .whitespaces)
                        guard !w.isEmpty, !words.contains(w) else { return }
                        words.append(w)
                        SharedStore.vocabulary = words
                        newWord = ""
                    }
                }.padding(.horizontal)
                List {
                    ForEach(words, id: \.self) { Text($0) }
                        .onDelete { idx in
                            words.remove(atOffsets: idx)
                            SharedStore.vocabulary = words
                        }
                }
                Text("詞彙會當 ASR 熱詞注入，也會給整理模型參考。")
                    .font(.footnote).foregroundStyle(.secondary).padding(.bottom)
            }
            .navigationTitle("個人詞彙表")
        }
    }
}

struct HistoryView: View {
    @State private var items: [SharedStore.HistoryItem] = []

    var body: some View {
        NavigationStack {
            List(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.refined.isEmpty ? item.transcript : item.refined)
                    if item.refined != item.transcript {
                        Text("逐字稿：\(item.transcript)")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Text(Date(timeIntervalSince1970: item.date),
                         format: .dateTime.month().day().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture { UIPasteboard.general.string = item.refined }
            }
            .navigationTitle("歷史紀錄")
            .toolbar {
                Button("清除全部", role: .destructive) {
                    SharedStore.clearHistory()
                    items = []
                }
            }
            .onAppear { items = SharedStore.loadHistory() }
        }
    }
}

struct SettingsView: View {
    @State private var asrKey = Settings.asrKey
    @State private var llmKey = Settings.llmKey
    @State private var sharedKey = Settings.sharedKey
    @State private var region = Settings.region
    @State private var asrModel = Settings.asrModel
    @State private var llmModel = Settings.llmModel
    @State private var refineEnabled = Settings.refineEnabled
    @State private var systemPrompt = Settings.systemPrompt.isEmpty ? RefineClient.systemPrompt : Settings.systemPrompt
    @State private var saved = false

    var body: some View {
        NavigationStack {
            Form {
                Section("API Key（存 Keychain，不進程式碼）") {
                    SecureField("DashScope API Key（ASR）", text: $asrKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle("LLM 共用同一把 key", isOn: $sharedKey)
                    if !sharedKey {
                        SecureField("LLM API Key", text: $llmKey)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }
                Section("服務") {
                    Picker("區域", selection: $region) {
                        ForEach(Settings.Region.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Text("台灣建議選新加坡，延遲較低；key 必須是同區域建立的。")
                        .font(.footnote).foregroundStyle(.secondary)
                    TextField("ASR model", text: $asrModel)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("整理 LLM model", text: $llmModel)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle("啟用 LLM 整理", isOn: $refineEnabled)
                }
                Section("整理提示詞（系統提示詞）") {
                    TextEditor(text: $systemPrompt)
                        .frame(minHeight: 180)
                        .font(.footnote)
                    Button("還原預設提示詞") { systemPrompt = RefineClient.systemPrompt }
                    Text("改完按下方儲存設定生效。整理模型照這份指示清理逐字稿。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Button("儲存設定") {
                        Settings.asrKey = asrKey.trimmingCharacters(in: .whitespaces)
                        Settings.sharedKey = sharedKey
                        if !sharedKey { Settings.llmKey = llmKey.trimmingCharacters(in: .whitespaces) }
                        Settings.region = region
                        Settings.asrModel = asrModel.trimmingCharacters(in: .whitespaces)
                        Settings.llmModel = llmModel.trimmingCharacters(in: .whitespaces)
                        Settings.refineEnabled = refineEnabled
                        Settings.systemPrompt = systemPrompt == RefineClient.systemPrompt ? "" : systemPrompt
                        saved = true
                    }
                    if saved { Text("已儲存").foregroundStyle(.green) }
                }
                Section("鍵盤啟用") {
                    Text("設定 → 一般 → 鍵盤 → 鍵盤 → 新增鍵盤 → 語音輸入鍵盤，再點進去開啟「允許完整取用權限」。使用前先在本 App 開啟待命模式。")
                        .font(.footnote)
                }
            }
            .navigationTitle("設定")
        }
    }
}
