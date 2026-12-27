import Foundation

/// 整理版和原文差太多就不用，留逐字稿：防止模型回答問題或整段改寫。
/// 只抓明顯跑掉的；刪贅字、改口、數字格式化、換幾個錯字都要能通過。
enum RefineGuard {
    // 門檻都在這裡，先放寬；覺得漏抓或誤擋就調這幾個
    static let newWords = 5          // 多出來的字在這個數目以內都放行，短句才不會誤擋
    static let newShare = 0.5        // 整理版裡超過這個比例是原文沒有的字，就不用
    static let longEnough = 20       // 原文有這麼長，才檢查是不是刪掉太多
    static let keptShare = 0.15      // 整理版短到只剩原文的這個比例，就不用

    static func strays(_ refined: String, from heard: String) -> Bool {
        let old = words(heard), new = words(refined)
        let added = new.count - common(old, new)
        if added > newWords, Double(added) > Double(new.count) * newShare { return true }
        // 連續重複的字（嗯嗯嗯、對對對）只算一次
        let distinct = zip(old, old.dropFirst()).filter { $0 != $1 }.count + (old.isEmpty ? 0 : 1)
        return distinct >= longEnough && Double(new.count) < Double(distinct) * keptShare
    }

    /// 數字的寫法會變（三點半 → 3:30、百分之五十 → 50%），兩邊都不比
    private static let numerals = Set("零〇一二两三四五六七八九十百千万亿点半分之")

    /// 一個漢字算一個，一個英文單字算一個；標點和數字不算，簡繁算同一個字。
    private static func words(_ text: String) -> [String] {
        var words: [String] = [], latin = ""
        for letter in Spelling.simplified(text).lowercased() + " " {
            if letter.isASCII, letter.isLetter { latin.append(letter); continue }
            if !latin.isEmpty { words.append(latin); latin = "" }
            if letter.isLetter, !numerals.contains(letter) { words.append(String(letter)) }
        }
        return words
    }

    /// 兩邊照順序都有的字數（最長共同子序列）
    private static func common(_ a: [String], _ b: [String]) -> Int {
        var ids: [String: Int] = [:]
        func id(_ word: String) -> Int {
            if let known = ids[word] { return known }
            ids[word] = ids.count
            return ids.count - 1
        }
        let a = a.map(id), b = b.map(id)
        var row = Array(repeating: 0, count: b.count + 1)
        for x in a {
            var corner = 0
            for j in b.indices {
                let above = row[j + 1]
                row[j + 1] = x == b[j] ? corner + 1 : max(above, row[j])
                corner = above
            }
        }
        return row[b.count]
    }
}
