import Foundation
import SQLite3

/// 各模型的單價，美元／每百萬 token。改價時只改這裡，並更新查詢日期。
/// 認不得的模型沒有單價，只記用量，不猜。
enum Pricing {
    static let checkedOn = "2026-12-26"
    // 總表 https://www.alibabacloud.com/help/en/model-studio/model-pricing
    // 快取單價 https://www.alibabacloud.com/help/en/model-studio/qwen3-8-flash
    struct Price {
        var input, output: Double
        /// 命中快取的輸入另有較低單價；語音辨識不支援快取
        var cached: Double
    }

    static let table: [Settings.Region: [(model: String, price: Price)]] = [
        .singapore: [
            (Settings.defaultASRModel, Price(input: 0.93, output: 0.70, cached: 0.93)),
            (Settings.legacyASRModel, Price(input: 0.93, output: 0.70, cached: 0.93)),
            (Settings.defaultLLMModel, Price(input: 0.15, output: 0.47, cached: 0.016)),
        ],
        .beijing: [
            (Settings.defaultASRModel, Price(input: 0.848, output: 0.636, cached: 0.848)),
            (Settings.legacyASRModel, Price(input: 0.848, output: 0.636, cached: 0.848)),
            (Settings.defaultLLMModel, Price(input: 0.113, output: 0.382, cached: 0.014)),
        ],
    ]

    static func cost(of usage: ModelUsage, model: String, region: Settings.Region) -> Double? {
        guard let price = table[region]?.first(where: { $0.model == model })?.price else { return nil }
        let cached = min(usage.cached, usage.input)
        let input = Double(usage.input - cached) * price.input + Double(cached) * price.cached
        let output = Double(usage.output) * price.output
        return (input + output) / 1_000_000
    }
}

/// 一次呼叫的用量。cached 已包含在 input 裡。
struct ModelUsage: Equatable {
    var input = 0
    var cached = 0
    var output = 0
    var estimated = false

    /// 語音辨識每秒的輸入 token。官方範例：4 秒多的錄音是 50–51 個。
    static let tokensPerSecond = 12.5

    /// 官方沒有公布字數換算；中日韓文字一字算一個，其他四個字元算一個。
    static func tokens(in text: String) -> Int {
        let wide = text.unicodeScalars.filter { $0.value >= 0x2E80 }.count
        return wide + (text.unicodeScalars.count - wide + 3) / 4
    }
}

/// 用量紀錄，存在 App Group 的 SQLite。只有數字、模型名稱和時間，沒有任何文字內容。
/// 每次呼叫一筆、各有自己的編號：同一筆寫兩次不會重複算，兩個行程同時寫也不會互相蓋掉。
final class UsageStore {
    enum Kind: String { case asr, refine, sentence }

    struct Line: Identifiable {
        var kind: Kind
        var model: String
        var input, cached, output, calls, estimated, unpriced: Int
        var usd: Double
        var id: String { kind.rawValue + model }
    }

    struct Report {
        var lines: [Line] = []
        var sentences = 0
        var seconds = 0.0
        var usd: Double { lines.reduce(0) { $0 + $1.usd } }
        var estimated: Int { lines.reduce(0) { $0 + $1.estimated } }
        var unpriced: Int { lines.reduce(0) { $0 + $1.unpriced } }
        func usd(_ kind: Kind) -> Double { lines.filter { $0.kind == kind }.reduce(0) { $0 + $1.usd } }
    }

    static let shared = UsageStore(file: defaultFile)
    static var defaultFile: URL {
        let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Shared.appGroup)
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return folder.appendingPathComponent("usage.sqlite")
    }

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "voiceinput.usage")

    init(file: URL) {
        sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        sqlite3_busy_timeout(db, 3000)   // 另一個行程正在寫就等它
        run("""
        CREATE TABLE IF NOT EXISTS usage (id TEXT PRIMARY KEY, at REAL, kind TEXT, model TEXT, region TEXT,
          input INTEGER, cached INTEGER, output INTEGER, estimated INTEGER, usd REAL, heard INTEGER, seconds REAL)
        """)
    }

    deinit { sqlite3_close(db) }

    /// 費用在這時用當下的單價算好存起來，之後改價不會動到以前的紀錄。
    func add(id: String, kind: Kind, model: String, region: Settings.Region, usage: ModelUsage, at: Date = Date()) {
        let usd = Pricing.cost(of: usage, model: model, region: region)
        queue.async {
            self.run("INSERT OR REPLACE INTO usage VALUES (?,?,?,?,?,?,?,?,?,?,0,0)",
                     [id, at.timeIntervalSince1970, kind.rawValue, model, region.rawValue,
                      usage.input, usage.cached, usage.output, usage.estimated ? 1 : 0, usd])
        }
    }

    /// 一句話只算一次，不管背後重送幾次。heard 是有沒有聽到內容。
    func addSentence(id: String, seconds: Double, heard: Bool, at: Date = Date()) {
        queue.async {
            self.run("INSERT OR REPLACE INTO usage VALUES (?,?,'sentence','','',0,0,0,0,0,?,?)",
                     [id, at.timeIntervalSince1970, heard ? 1 : 0, seconds])
        }
    }

    func clear() { queue.async { self.run("DELETE FROM usage") } }

    /// component 是 .day 或 .month，nil 是全部。跨日跨月看手機現在的時區。
    func report(_ component: Calendar.Component?, now: Date = Date(), timeZone: TimeZone = .current) -> Report {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let range = component.flatMap { calendar.dateInterval(of: $0, for: now) }
        let bounds: [Any?] = [range?.start.timeIntervalSince1970 ?? 0.0,
                              range?.end.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude]
        var report = Report()
        queue.sync {
            _ = run("""
            SELECT kind, model, SUM(input), SUM(cached), SUM(output), COUNT(*), SUM(estimated), SUM(usd IS NULL),
              TOTAL(usd), SUM(heard), TOTAL(seconds)
            FROM usage WHERE at >= ? AND at < ? GROUP BY kind, model ORDER BY kind, model
            """, bounds) { row in
                func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(row, column)) }
                func text(_ column: Int32) -> String { sqlite3_column_text(row, column).map { String(cString: $0) } ?? "" }
                guard let kind = Kind(rawValue: text(0)) else { return }
                if kind == .sentence {
                    report.sentences = int(9)
                    report.seconds = sqlite3_column_double(row, 10)
                } else {
                    report.lines.append(Line(kind: kind, model: text(1), input: int(2), cached: int(3), output: int(4),
                                             calls: int(5), estimated: int(6), unpriced: int(7),
                                             usd: sqlite3_column_double(row, 8)))
                }
            }
        }
        return report
    }

    /// 第一筆紀錄的時間；還沒有紀錄是 nil。
    var firstDate: Date? {
        var found: Date?
        queue.sync {
            _ = run("SELECT at FROM usage ORDER BY at LIMIT 1") {
                found = Date(timeIntervalSince1970: sqlite3_column_double($0, 0))
            }
        }
        return found
    }

    @discardableResult
    private func run(_ sql: String, _ values: [Any?] = [], row: ((OpaquePointer) -> Void)? = nil) -> Bool {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else { return false }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case let value as String:
                // -1 是 SQLITE_TRANSIENT：請 SQLite 自己複製一份
                sqlite3_bind_text(statement, position, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case let value as Int: sqlite3_bind_int64(statement, position, Int64(value))
            case let value as Double: sqlite3_bind_double(statement, position, value)
            default: sqlite3_bind_null(statement, position)
            }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row?(statement)
            case SQLITE_DONE: return true
            default: return false
            }
        }
    }
}

/// 金額顯示。底層一律存美元，台幣只在顯示時換算。
enum Money {
    static func twd(_ usd: Double, rate: Double = Settings.usdToTWD) -> String {
        let value = usd * rate
        if value > 0, value < 0.01 { return "不到 NT$0.01" }
        return "NT$" + value.formatted(.number.precision(.fractionLength(2)))
    }
    static func usd(_ value: Double) -> String {
        if value > 0, value < 0.0001 { return "不到 US$0.0001" }
        return "US$" + value.formatted(.number.precision(.fractionLength(4)))
    }
}
