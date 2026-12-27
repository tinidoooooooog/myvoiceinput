import Foundation

/// 辨識回來的字轉成繁體，並照詞彙表的寫法寫。即時文字、正式結果和補送都走這裡，三邊才會一致。
enum Spelling {
    /// 伺服器一次最多收 2000 個熱詞
    static let hotWordLimit = 2000

    static func written(_ text: String, vocabulary: [String] = SharedStore.vocabulary) -> String {
        var letters = Array(praise(convert(text, "Hans-Hant")))
        let plain = simplified(letters)
        guard plain.count == letters.count else { return String(letters) }   // 對不齊就不套詞彙，免得換錯字

        var words: [Int: [String: [String]]] = [:]   // 長度 → 簡體寫法 → 使用者的寫法
        for word in vocabulary where !word.isEmpty {
            let key = simplified(Array(word))
            guard key.count == word.count else { continue }
            words[key.count, default: [:]][String(key), default: []].append(word)
        }
        var taken = Array(repeating: false, count: letters.count)
        for length in words.keys.sorted(by: >) where length <= letters.count {   // 長的詞先比
            var start = 0
            while start + length <= letters.count {
                let range = start..<start + length
                guard !taken[range].contains(true), let spellings = words[length]?[String(plain[range])] else {
                    start += 1
                    continue
                }
                if !spellings.contains(String(letters[range])) { letters.replaceSubrange(range, with: spellings[0]) }
                for i in range { taken[i] = true }
                start += length
            }
        }
        return String(letters)
    }

    /// 熱詞除了使用者的寫法，也附上簡體寫法。額滿時先留使用者的寫法。
    static func hotWords(_ vocabulary: [String] = SharedStore.vocabulary) -> [String] {
        var seen = Set<String>()
        let all = vocabulary + vocabulary.map(simplified)
        return Array(all.filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(hotWordLimit))
    }

    /// 系統把「赞」一律轉成「贊」。台灣稱讚的意思用「讚」，只有贊助、贊成這些詞用「贊」。
    private static func praise(_ text: String) -> String {
        var letters = Array(text)
        for i in letters.indices where letters[i] == "贊" {
            let before = i > 0 ? letters[i - 1] : " ", after = i + 1 < letters.count ? letters[i + 1] : " "
            let keeps = before == "參" || "助成同許".contains(after) && !"稱點按誇".contains(before)
            if !keeps { letters[i] = "讚" }
        }
        return String(letters)
    }

    static func simplified(_ text: String) -> String { convert(text, "Hant-Hans") }
    private static func simplified(_ letters: [Character]) -> [Character] { Array(simplified(String(letters))) }

    private static func convert(_ text: String, _ way: String) -> String {
        text.applyingTransform(StringTransform(way), reverse: false) ?? text
    }
}
