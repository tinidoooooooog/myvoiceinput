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

    enum Region: String, CaseIterable {
        case beijing = "北京"
        case singapore = "新加坡"
        var asrEndpoint: String {
            switch self {
            case .beijing:   return "wss://dashscope.aliyuncs.com/api-ws/v1/inference"
            case .singapore: return "wss://dashscope-intl.aliyuncs.com/api-ws/v1/inference"
            }
        }
        var llmBase: String {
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
        get { d.string(forKey: "asrModel") ?? "qwen-audio-3.1-asr-flash-streaming" }
        set { d.set(newValue, forKey: "asrModel") }
    }
    static var llmModel: String {
        get { d.string(forKey: "llmModel") ?? "qwen3.8-flash" }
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
    /// 共享 keychain access group；免費簽名可能失效，失敗時靠 App Group fallback。
    private static let accessGroup = "com.chechangche.voiceinput.shared"

    /// 回傳是否成功寫入（或成功刪除空值）。失敗時呼叫端才寫明文 fallback。
    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
