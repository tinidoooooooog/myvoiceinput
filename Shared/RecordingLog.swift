import Foundation
import os

/// 鍵盤直接錄音的檢查紀錄，出問題時看得出卡在哪。只存在手機、不上傳，沒有任何說話內容。
struct RecordingLog: Codable, Identifiable {
    enum Kind: String, Codable { case ok, permission, capture, connection, closed }

    var id: String
    var at = Date().timeIntervalSince1970
    var kind = Kind.ok
    var detail = ""              // 錯誤代號，例如 NotAllowedError
    var opened: Double?          // 按下到真的開始收音，幾秒
    var usedMB = Memory.usedMB
    var freeMB = Memory.freeMB   // 離系統上限還有多少；模擬器沒有上限，是 0
    var released: Bool?          // 結束後麥克風有沒有真的關掉

    private static let key = "recordingLogs"

    static var all: [RecordingLog] {
        Shared.defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([RecordingLog].self, from: $0) } ?? []
    }
    static func clear() { Shared.defaults.removeObject(forKey: key) }

    /// 每句話一筆，同一句再寫就是更新。
    static func update(_ id: String, _ change: (inout RecordingLog) -> Void) {
        var logs = all
        var log = logs.first { $0.id == id } ?? RecordingLog(id: id)
        change(&log)
        if log.kind != .closed {   // 被系統關掉的那筆，要留著關掉前最後量到的數字
            log.usedMB = max(log.usedMB, Memory.usedMB)
            log.freeMB = min(log.freeMB, Memory.freeMB)
        }
        logs.removeAll { $0.id == id }
        Shared.defaults.set(try? JSONEncoder().encode(Array(([log] + logs).prefix(20))), forKey: key)
    }

    static func failed(_ id: String, _ kind: Kind, _ detail: String) {
        update(id) { $0.kind = kind; $0.detail = detail }
    }

    var title: String {
        switch kind {
        case .ok: return "正常"
        case .permission: return "權限：麥克風沒有允許"
        case .capture: return "收音：鍵盤開不了麥克風，或中途被拿走"
        case .connection: return "連線：和辨識服務的連線斷掉或被拒絕"
        case .closed: return "記憶體：錄音中鍵盤被系統關掉，可能是記憶體不夠"
        }
    }

    var note: String {
        var parts: [String] = []
        if let opened { parts.append(String(format: "%.1f 秒開始收音", opened)) }
        parts.append("鍵盤用了 \(usedMB) MB" + (freeMB > 0 ? "，還能用 \(freeMB) MB" : ""))
        if let released { parts.append(released ? "麥克風已關閉" : "麥克風沒關成功") }
        if !detail.isEmpty { parts.append("代號 \(detail)") }
        return parts.joined(separator: "，")
    }
}

enum Memory {
    /// 系統拿來判斷要不要關掉這個行程的那個數字。
    static var usedMB: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
    }
    static var freeMB: Int { Int(os_proc_available_memory() / 1_048_576) }
}
