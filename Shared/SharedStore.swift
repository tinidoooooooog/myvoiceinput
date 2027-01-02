import Foundation

/// 主 App 與鍵盤擴充共享的常數與狀態。
/// 兩邊都編譯這份檔案，透過 App Group UserDefaults + Darwin notification 溝通。
enum Shared {
    static let appGroup = "group.com.chechangche.voiceinput"
    static let defaults = UserDefaults(suiteName: appGroup)!

    // Darwin notification 名稱
    enum Notify {
        static let startDictation = "com.chechangche.voiceinput.start"
        static let stopDictation  = "com.chechangche.voiceinput.stop"
        /// 聆聽中在鍵盤上改了字，內容在 SharedStore.edits
        static let editDictation  = "com.chechangche.voiceinput.edit"
        /// 鍵盤已經離開那個輸入框：收鍵盤、換輸入法、換 App 或換到別的輸入框
        static let leaveDictation = "com.chechangche.voiceinput.leave"
        static let stateChanged   = "com.chechangche.voiceinput.state"
    }

    enum Key {
        static let stateJSON     = "dictationState"
        static let heartbeat     = "engineHeartbeat"      // TimeInterval
        static let vocabulary    = "vocabulary"           // [String]
        static let historyJSON   = "history"
        static let inputContext  = "inputContext"         // InputContext，取用一次就刪
        static let edits         = "spokenEdits"          // [SpokenEdit]，這一句聆聽中改過的地方
        static let keyboardBeat  = "keyboardBeat"         // 錄音中鍵盤的報到，開機後秒數
        static let notice        = "notice"               // 下次看到鍵盤或 App 要說的一句話，看過就刪
        static let drafts        = "keyboardDrafts"       // [Draft]，鍵盤直接錄音還沒存好的句子
        static let lateRefined   = "lateRefined"          // [[sessionID, 整理版]]
        static let audioLevel    = "audioLevel"           // 0...1，錄音時的即時音量
        static let keyboardReady = "keyboardReady"        // 鍵盤曾在完整取用下開啟過
    }
}

enum RecordingLimit {
    /// 鍵盤每 0.25 秒報到一次，連續 12 次沒來才算它已經不在，一兩秒的卡頓不會誤停。
    static let keyboard: TimeInterval = 3
}

/// 聽寫流程狀態機。主 App 寫、鍵盤讀。
struct DictationState: Codable {
    enum Phase: String, Codable {
        case idle
        case recording      // 錄音中，partialText 即時更新
        case finalizing     // 已放開，等 ASR 收尾
        case transcript     // 逐字稿就緒，鍵盤應立即插入
        case refining       // LLM 整理中
        case refined        // 整理版就緒，鍵盤應刪舊文插入整理版
        case error
    }
    var phase: Phase = .idle
    var sessionID: String = ""
    var partialText: String = ""
    /// partialText 裡有上次手動改過之後新講的字
    var hasNew: Bool = false
    /// 已經照著做的手動修改，到第幾次
    var edits: Int = 0
    var transcript: String = ""
    var refinedText: String = ""
    var errorMessage: String = ""
    var updatedAt: TimeInterval = 0
    /// 實際用來辨識的模型，以及是不是因為原本的沒接通才換的
    var asrModel: String = ""
    var usedFallback: Bool = false
    /// 主 App 判斷使用者已經離開而停止。鍵盤就算還在畫面上，也不能再寫字
    var left: Bool = false
    /// 量測：放開按鈕的時間戳（主 App 收到 stop 時）
    var stopAt: TimeInterval = 0
    var transcriptAt: TimeInterval = 0
    var refinedAt: TimeInterval = 0
}

/// 開始說話那一刻，游標前後的文字。
struct InputContext: Codable, Equatable {
    var before = ""
    var after = ""
    var savedAt: TimeInterval = Date().timeIntervalSince1970

    /// 只取游標附近的一小段
    var clipped: InputContext {
        InputContext(before: String(before.suffix(500)), after: String(after.prefix(200)), savedAt: savedAt)
    }
}

enum SharedStore {
    static func saveState(_ state: DictationState) {
        var s = state
        s.updatedAt = Date().timeIntervalSince1970
        if let data = try? JSONEncoder().encode(s) {
            Shared.defaults.set(data, forKey: Shared.Key.stateJSON)
        }
        DarwinNotify.post(Shared.Notify.stateChanged)
    }

    static func loadState() -> DictationState {
        guard let data = Shared.defaults.data(forKey: Shared.Key.stateJSON),
              let s = try? JSONDecoder().decode(DictationState.self, from: data)
        else { return DictationState() }
        return s
    }

    // MARK: 心跳（主 App 背景 session 存活證明）
    static func beat() {
        Shared.defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.heartbeat)
    }
    static func stopBeat() {
        Shared.defaults.removeObject(forKey: Shared.Key.heartbeat)
    }
    static var engineAlive: Bool {
        let t = Shared.defaults.double(forKey: Shared.Key.heartbeat)
        return Date().timeIntervalSince1970 - t < 5
    }

    /// 錄音中鍵盤一直更新。用開機後秒數，調整時鐘不會誤判。
    static var keyboardBeat: TimeInterval {
        get { Shared.defaults.double(forKey: Shared.Key.keyboardBeat) }
        set { Shared.defaults.set(newValue, forKey: Shared.Key.keyboardBeat) }
    }

    // MARK: 自動結束的提示
    static func saveNotice(_ text: String) { Shared.defaults.set(text, forKey: Shared.Key.notice) }
    static func takeNotice() -> String? {
        defer { Shared.defaults.removeObject(forKey: Shared.Key.notice) }
        return Shared.defaults.string(forKey: Shared.Key.notice)
    }

    // MARK: 即時音量（主 App 寫、鍵盤的波形讀）
    static var audioLevel: Float {
        get { Shared.defaults.float(forKey: Shared.Key.audioLevel) }
        set { Shared.defaults.set(newValue, forKey: Shared.Key.audioLevel) }
    }

    // MARK: 詞彙表
    static var vocabulary: [String] {
        get { Shared.defaults.stringArray(forKey: Shared.Key.vocabulary) ?? [] }
        set { Shared.defaults.set(newValue, forKey: Shared.Key.vocabulary) }
    }

    // MARK: 輸入框前文（鍵盤寫、主 App 讀）
    static func saveContext(_ context: InputContext) {
        Shared.defaults.set(try? JSONEncoder().encode(context.clipped), forKey: Shared.Key.inputContext)
    }
    static func clearContext() { Shared.defaults.removeObject(forKey: Shared.Key.inputContext) }
    /// 取出就刪。只有鍵盤開始的錄音會呼叫；超過 5 秒的是別次留下的，不採用。
    static func takeContext() -> InputContext? {
        defer { clearContext() }
        guard Settings.usesFieldContext,
              let data = Shared.defaults.data(forKey: Shared.Key.inputContext),
              let context = try? JSONDecoder().decode(InputContext.self, from: data),
              abs(Date().timeIntervalSince1970 - context.savedAt) < 5 else { return nil }
        return context
    }
    /// 舊版把前文一直留著，升級後清掉。
    static func removeOldContext() {
        for key in ["contextBefore", "contextAfter", "hostAppID"] { Shared.defaults.removeObject(forKey: key) }
    }

    // MARK: 聆聽中的手動修改（只有鍵盤寫、只有主 App 讀，靠編號分辨做過的）
    static var edits: [SpokenEdit] {
        get { Shared.defaults.data(forKey: Shared.Key.edits).flatMap { try? JSONDecoder().decode([SpokenEdit].self, from: $0) } ?? [] }
        set {
            if newValue.isEmpty { Shared.defaults.removeObject(forKey: Shared.Key.edits) }
            else { Shared.defaults.set(try? JSONEncoder().encode(newValue), forKey: Shared.Key.edits) }
        }
    }

    // MARK: 遲到的整理版（下一句已經開始錄，上一句才整理好）
    static var lateRefined: [[String]] {
        Shared.defaults.array(forKey: Shared.Key.lateRefined) as? [[String]] ?? []
    }
    static func addLateRefined(sessionID: String, text: String) {
        Shared.defaults.set(Array((lateRefined + [[sessionID, text]]).suffix(5)), forKey: Shared.Key.lateRefined)
        DarwinNotify.post(Shared.Notify.stateChanged)
    }

    // MARK: 鍵盤直接錄音的草稿
    struct Draft: Codable {
        var id: String
        var text: String
        var recording: Bool        // 還在收音；false 是已經結束、在等結果
        var pid = getpid()
        var at = ProcessInfo.processInfo.systemUptime
    }
    private static var drafts: [Draft] {
        get { Shared.defaults.data(forKey: Shared.Key.drafts).flatMap { try? JSONDecoder().decode([Draft].self, from: $0) } ?? [] }
        set {
            if newValue.isEmpty { Shared.defaults.removeObject(forKey: Shared.Key.drafts) }
            else { Shared.defaults.set(try? JSONEncoder().encode(newValue), forKey: Shared.Key.drafts) }
        }
    }
    static func saveDraft(id: String, text: String, recording: Bool) {
        save(Draft(id: id, text: text, recording: recording))
    }
    static func save(_ draft: Draft) { drafts = drafts.filter { $0.id != draft.id }.suffix(4) + [draft] }
    static func removeDraft(_ id: String) {
        let left = drafts.filter { $0.id != id }
        if left.count != drafts.count { drafts = left }
    }
    /// 鍵盤行程不見了（或被系統暫停）：已經辨識到的字存進歷史。
    /// 只是被暫停的話，之後收完會用同一個編號換成完整版，不會變成兩筆。
    static func recoverDrafts() {
        let now = ProcessInfo.processInfo.systemUptime
        let lost = drafts.filter { $0.pid != getpid() && ($0.at > now || now - $0.at > RecordingLimit.keyboard) }
        for draft in lost {
            removeDraft(draft.id)
            if !draft.text.isEmpty { appendHistory(id: draft.id, transcript: draft.text, refined: draft.text) }
            saveNotice(draft.text.isEmpty ? "已自動結束，沒辨識成功" : "已自動結束，內容在歷史紀錄")
            if draft.recording { RecordingLog.failed(draft.id, .closed, "") }
        }
    }

    // MARK: 歷史
    struct HistoryItem: Codable, Identifiable {
        var id: String = UUID().uuidString
        var date: TimeInterval = Date().timeIntervalSince1970
        var transcript: String
        var refined: String
    }
    static func loadHistory() -> [HistoryItem] {
        guard let data = Shared.defaults.data(forKey: Shared.Key.historyJSON),
              let items = try? JSONDecoder().decode([HistoryItem].self, from: data)
        else { return [] }
        return items
    }
    /// 同一個編號再存一次是更新，不會多一筆。
    static func appendHistory(id: String = UUID().uuidString, transcript: String, refined: String) {
        var items = loadHistory()
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].transcript = transcript
            items[index].refined = refined
        } else {
            items.insert(HistoryItem(id: id, transcript: transcript, refined: refined), at: 0)
        }
        items = Array(items.prefix(200))
        if let data = try? JSONEncoder().encode(items) {
            Shared.defaults.set(data, forKey: Shared.Key.historyJSON)
        }
    }
    static func clearHistory() {
        Shared.defaults.removeObject(forKey: Shared.Key.historyJSON)
    }
}

/// Darwin notification：跨 process 通知（鍵盤 <-> 主 App）
enum DarwinNotify {
    static func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString), nil, nil, true)
    }

    /// 回傳 observer token，呼叫端需持有。
    static func observe(_ name: String, handler: @escaping () -> Void) -> AnyObject {
        let box = ObserverBox(handler: handler)
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center,
            Unmanaged.passUnretained(box).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                Unmanaged<ObserverBox>.fromOpaque(observer).takeUnretainedValue().handler()
            },
            name as CFString, nil, .deliverImmediately)
        return box
    }

    private final class ObserverBox {
        let handler: () -> Void
        init(handler: @escaping () -> Void) { self.handler = handler }
        // 通知中心只記位址、不持有；不取消的話，鍵盤關掉後下一次通知會碰到已釋放的記憶體
        deinit {
            CFNotificationCenterRemoveEveryObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
        }
    }
}
