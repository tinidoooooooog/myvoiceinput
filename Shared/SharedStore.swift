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
        static let stateChanged   = "com.chechangche.voiceinput.state"
    }

    enum Key {
        static let stateJSON     = "dictationState"
        static let heartbeat     = "engineHeartbeat"      // TimeInterval
        static let vocabulary    = "vocabulary"           // [String]
        static let historyJSON   = "history"
        static let contextBefore = "contextBefore"
        static let contextAfter  = "contextAfter"
        static let hostAppID     = "hostAppID"
        static let clipboardMode = "clipboardMode"        // 動作按鈕模式：結果進剪貼簿
        static let lateRefined   = "lateRefined"          // [[sessionID, 整理版]]
        static let audioLevel    = "audioLevel"           // 0...1，錄音時的即時音量
        static let keyboardReady = "keyboardReady"        // 鍵盤曾在完整取用下開啟過
    }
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
    var transcript: String = ""
    var refinedText: String = ""
    var errorMessage: String = ""
    var updatedAt: TimeInterval = 0
    /// 量測：放開按鈕的時間戳（主 App 收到 stop 時）
    var stopAt: TimeInterval = 0
    var transcriptAt: TimeInterval = 0
    var refinedAt: TimeInterval = 0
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

    // MARK: 上下文（鍵盤寫、主 App 讀）
    static func saveContext(before: String, after: String, hostAppID: String?) {
        Shared.defaults.set(String(before.suffix(500)), forKey: Shared.Key.contextBefore)
        Shared.defaults.set(String(after.prefix(200)), forKey: Shared.Key.contextAfter)
        Shared.defaults.set(hostAppID ?? "", forKey: Shared.Key.hostAppID)
    }
    static var contextBefore: String { Shared.defaults.string(forKey: Shared.Key.contextBefore) ?? "" }
    static var contextAfter: String { Shared.defaults.string(forKey: Shared.Key.contextAfter) ?? "" }
    static var hostAppID: String { Shared.defaults.string(forKey: Shared.Key.hostAppID) ?? "" }

    // MARK: 遲到的整理版（下一句已經開始錄，上一句才整理好）
    static var lateRefined: [[String]] {
        Shared.defaults.array(forKey: Shared.Key.lateRefined) as? [[String]] ?? []
    }
    static func addLateRefined(sessionID: String, text: String) {
        Shared.defaults.set(Array((lateRefined + [[sessionID, text]]).suffix(5)), forKey: Shared.Key.lateRefined)
        DarwinNotify.post(Shared.Notify.stateChanged)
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
    static func appendHistory(transcript: String, refined: String) {
        var items = loadHistory()
        items.insert(HistoryItem(transcript: transcript, refined: refined), at: 0)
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
