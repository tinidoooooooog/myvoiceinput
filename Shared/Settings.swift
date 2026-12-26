import Foundation
import Security

/// 使用者設定，存 App Group UserDefaults（主 App 寫、兩邊讀）。
/// API key 存 Keychain（共享 access group）。只有 Keychain 寫入失敗時
///（免費簽名下 keychain sharing 可能被 SideStore 重簽剝除）才寫一份明文
/// fallback 到 App Group 容器；Keychain 成功時主動刪除 fallback，不留明文。
/// 取捨：fallback 的 key 是明文，同裝置其他 App 讀不到（沙盒隔離），
/// 但不如 Keychain 有硬體保護。自用可接受，介意者請只用付費開發者帳號簽名。
enum Settings {
    private static var d: UserDefaults { Shared.defaults }

    /// UI check 的假伺服器。只有模擬器的 Debug 版能改，正式版永遠是 nil
    #if DEBUG && targetEnvironment(simulator)
    static var testServer: String? {
        get { d.string(forKey: "testServer") }   // 放共用區，鍵盤行程也讀得到
        set { d.set(newValue, forKey: "testServer") }
    }
    #else
    static let testServer: String? = nil
    #endif

    /// 舊版的 Keychain 寫入一直失敗，金鑰都在明文備份裡；搬進 Keychain 後刪掉備份。
    static func migratePlaintextKeys() {
        for account in ["asrKey", "llmKey"] {
            guard let old = d.string(forKey: account + "Fallback") else { continue }
            if old.isEmpty || KeychainStore.set(old, for: account) {
                d.removeObject(forKey: account + "Fallback")
            }
        }
    }

    static let defaultASRModel = "qwen-audio-3.1-asr-flash-message"
    static let defaultLLMModel = "qwen3.8-flash"
    /// 舊的預設。新模型被拒絕時退回這個，參數也用最基本的。
    static let legacyASRModel = "qwen-audio-3.1-asr-flash-streaming"

    /// 舊版按「儲存」會把當時的預設模型一起存下來。只換一次；之後使用者自己改回舊模型就尊重。
    static func migrateASRModel() {
        guard !d.bool(forKey: "asrModelMoved") else { return }
        if d.string(forKey: "asrModel") == legacyASRModel { d.removeObject(forKey: "asrModel") }
        d.set(true, forKey: "asrModelMoved")
    }

    enum Region: String, CaseIterable {
        case beijing = "北京"
        case singapore = "新加坡"
        var asrEndpoint: String {
            if let testServer = Settings.testServer { return "ws://\(testServer)/asr" }
            switch self {
            case .beijing:   return "wss://dashscope.aliyuncs.com/api-ws/v1/inference"
            case .singapore: return "wss://dashscope-intl.aliyuncs.com/api-ws/v1/inference"
            }
        }
        var llmBase: String {
            if let testServer = Settings.testServer { return "http://\(testServer)/v1" }
            switch self {
            case .beijing:   return "https://dashscope.aliyuncs.com/compatible-mode/v1"
            case .singapore: return "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"
            }
        }
    }

    static var region: Region {
        get { Region(rawValue: d.string(forKey: "region") ?? "") ?? .singapore }
        set { d.set(newValue.rawValue, forKey: "region") }
    }
    static var asrModel: String {
        get { d.string(forKey: "asrModel") ?? defaultASRModel }
        set {
            // 沒改過就不存，之後換預設才跟得上
            if newValue.isEmpty || newValue == defaultASRModel { d.removeObject(forKey: "asrModel") }
            else { d.set(newValue, forKey: "asrModel") }
        }
    }
    static var llmModel: String {
        get { d.string(forKey: "llmModel") ?? defaultLLMModel }
        set { d.set(newValue, forKey: "llmModel") }
    }
    static var systemPrompt: String {
        get { d.string(forKey: "systemPrompt") ?? "" }   // 空 = 用預設
        set { d.set(newValue, forKey: "systemPrompt") }
    }
    static var refineEnabled: Bool {
        get { d.object(forKey: "refineEnabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "refineEnabled") }
    }
    /// 用鍵盤說話時，把游標附近的文字一起送去辨識和整理
    static var usesFieldContext: Bool {
        get { d.object(forKey: "usesFieldContext") as? Bool ?? true }
        set { d.set(newValue, forKey: "usesFieldContext") }
    }
    /// 系統的語音處理（降噪、回音消除）。實驗功能，預設關
    static var noiseReduction: Bool {
        get { d.bool(forKey: "noiseReduction") }
        set { d.set(newValue, forKey: "noiseReduction") }
    }
    /// 鍵盤自己收音，不必先開待命。實驗功能，測試版預設開
    static var keyboardRecording: Bool {
        get { d.object(forKey: "keyboardRecording") as? Bool ?? true }
        set { d.set(newValue, forKey: "keyboardRecording") }
    }
    /// 1 美元換多少新台幣。固定值，使用者可以改；不連外抓即時匯率
    static let defaultUSDToTWD = 33.0
    static var usdToTWD: Double {
        get { d.object(forKey: "usdToTWD") as? Double ?? defaultUSDToTWD }
        set { d.set(newValue, forKey: "usdToTWD") }
    }
    /// ASR 與 LLM 共用同一把 DashScope key（預設開）
    static var sharedKey: Bool {
        get { d.object(forKey: "sharedKey") as? Bool ?? true }
        set { d.set(newValue, forKey: "sharedKey") }
    }

    static var asrKey: String {
        get { KeychainStore.get("asrKey") ?? d.string(forKey: "asrKeyFallback") ?? "" }
        set {
            if KeychainStore.set(newValue, for: "asrKey") {
                d.removeObject(forKey: "asrKeyFallback")  // Keychain 成功，不留明文
            } else {
                d.set(newValue, forKey: "asrKeyFallback")
            }
        }
    }
    static var llmKey: String {
        get {
            if sharedKey { return asrKey }
            return KeychainStore.get("llmKey") ?? d.string(forKey: "llmKeyFallback") ?? ""
        }
        set {
            if KeychainStore.set(newValue, for: "llmKey") {
                d.removeObject(forKey: "llmKeyFallback")
            } else {
                d.set(newValue, forKey: "llmKeyFallback")
            }
        }
    }
}

enum KeychainStore {
    private static let service = "com.chechangche.voiceinput"
    // 不指定 access group：系統會用 entitlement 的第一個群組（就是共享的那個）。
    // 自己寫名稱必須含團隊代碼，少了會直接寫入失敗。

    /// 回傳是否成功寫入（或成功刪除空值）。失敗時呼叫端才寫明文 fallback。
    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        // 讀得回來才算數，呼叫端會依此刪掉明文備份
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess && get(account) == value
    }

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
