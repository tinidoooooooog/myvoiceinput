import SwiftUI

/// 編輯中的設定。按「儲存」才寫回，離開畫面前看得出有沒有改過。
struct SettingsDraft: Equatable {
    var asrKey = Settings.asrKey
    var sharedKey = Settings.sharedKey
    var llmKey = Settings.sharedKey ? "" : Settings.llmKey
    var region = Settings.region
    var asrModel = Settings.asrModel
    var llmModel = Settings.llmModel
    var refineEnabled = Settings.refineEnabled
    var usesFieldContext = Settings.usesFieldContext
    var noiseReduction = Settings.noiseReduction
    var keyboardRecording = Settings.keyboardRecording
    var systemPrompt = Settings.systemPrompt.isEmpty ? RefineClient.systemPrompt : Settings.systemPrompt

    var usesDefaultPrompt: Bool { systemPrompt == RefineClient.systemPrompt }

    func save() {
        Settings.asrKey = asrKey.trimmingCharacters(in: .whitespaces)
        Settings.sharedKey = sharedKey
        if !sharedKey { Settings.llmKey = llmKey.trimmingCharacters(in: .whitespaces) }
        Settings.region = region
        Settings.asrModel = asrModel.trimmingCharacters(in: .whitespaces)
        Settings.llmModel = llmModel.trimmingCharacters(in: .whitespaces)
        Settings.refineEnabled = refineEnabled
        Settings.usesFieldContext = usesFieldContext
        Settings.noiseReduction = noiseReduction
        Settings.keyboardRecording = keyboardRecording
        if !usesFieldContext { SharedStore.clearContext() }
        Settings.systemPrompt = usesDefaultPrompt ? "" : systemPrompt
    }
}

struct SettingsView: View {
    @EnvironmentObject private var engine: RecordingEngine
    @State private var draft = SettingsDraft()
    @State private var saved = SettingsDraft()
    @State private var justSaved = false
    @State private var showsKeyboardGuide = false

    private var changed: Bool { draft != saved }

    var body: some View {
        NavigationStack {
            Form {
                Section { UsageLink() }
                Section {
                    SecureField("API Key", text: $draft.asrKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Picker("金鑰所在區域", selection: $draft.region) {
                        ForEach(Settings.Region.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                } header: {
                    Text("阿里雲百煉")
                } footer: {
                    Text("選建立 API Key 時的區域。在台灣選新加坡通常比較快。金鑰只存在這支手機。")
                }
                Section {
                    Toggle("說完自動整理", isOn: $draft.refineEnabled)
                        .tint(.green)
                    NavigationLink {
                        PromptEditor(draft: $draft)
                    } label: {
                        LabeledContent("整理規則", value: draft.usesDefaultPrompt ? "預設" : "自訂")
                    }
                    .disabled(!draft.refineEnabled)
                } footer: {
                    Text("去掉贅字，改口時只留最後的說法。關掉就直接用逐字稿。")
                }
                ListeningSettings(draft: $draft)
                Section {
                    Button("加入免拍字鍵盤的步驟") { showsKeyboardGuide = true }
                    NavigationLink("進階") { AdvancedSettings(draft: $draft) }
                }
                Section {
                    NavigationLink("第三方授權") { NoticesView() }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("設定")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(justSaved && !changed ? "已儲存" : "儲存", action: save)
                        .fontWeight(.semibold)
                        .disabled(!changed)
                }
            }
            .sheet(isPresented: $showsKeyboardGuide) { KeyboardGuide() }
        }
        .sensoryFeedback(.success, trigger: justSaved) { _, new in new }
        .onChange(of: changed) { _, new in if new { justSaved = false } }
    }

    private func save() {
        let noiseChanged = draft.noiseReduction != saved.noiseReduction
        draft.save()
        saved = draft
        if noiseChanged { engine.noiseReductionChanged() }
        justSaved = true
    }
}

struct ListeningSettings: View {
    @Binding var draft: SettingsDraft

    var body: some View {
        Section {
            Toggle("鍵盤直接錄音（實驗）", isOn: $draft.keyboardRecording).tint(.green)
            NavigationLink("鍵盤錄音紀錄") { RecordingLogView() }
        } footer: {
            Text("在其他 App 按鍵盤上的麥克風就能說話，不用先開待命。鍵盤收不到聲音時，會請你改開待命。這不是 iOS 正式開放的做法，系統更新後可能失效。")
        }
        Section {
            Toggle("參考輸入框前文", isOn: $draft.usesFieldContext).tint(.green)
        } footer: {
            Text("用鍵盤說話時，游標附近的文字會一起送到阿里雲，幫助認出人名和同音字。手機裡用一次就刪。關掉就不送。")
        }
        Section {
            Toggle("降噪（實驗）", isOn: $draft.noiseReduction).tint(.green)
        } footer: {
            Text("吵的地方可以試試。可能會壓低其他聲音，也比較耗電。旁邊的人說話或唱歌，不一定擋得掉。")
        }
    }
}

private struct PromptEditor: View {
    @Binding var draft: SettingsDraft

    var body: some View {
        Form {
            Section {
                TextEditor(text: $draft.systemPrompt).frame(minHeight: 320)
            } footer: {
                Text("整理模型會照這份規則修改逐字稿。改完回上一頁按「儲存」。")
            }
            Button("還原預設規則") { draft.systemPrompt = RefineClient.systemPrompt }
                .disabled(draft.usesDefaultPrompt)
        }
        .navigationTitle("整理規則")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AdvancedSettings: View {
    @Binding var draft: SettingsDraft

    var body: some View {
        Form {
            Section("模型") {
                field("語音辨識", text: $draft.asrModel)
                field("整理", text: $draft.llmModel)
            }
            Section {
                Toggle("整理也用同一把 API Key", isOn: $draft.sharedKey).tint(.green)
                if !draft.sharedKey {
                    SecureField("整理用的 API Key", text: $draft.llmKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            } footer: {
                Text("改完回上一頁按「儲存」。")
            }
        }
        .navigationTitle("進階")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.footnote).foregroundStyle(.secondary)
            TextField(title, text: text)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
    }
}
