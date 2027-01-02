import Foundation

/// 辨識回來的句子怎麼接成一段話。伺服器看到停頓就當一句講完並補標點，但停下來可能只是在想。
enum Pauses {
    /// 因為停頓加在頭尾的句號、逗號、頓號拿掉，直接接下去。「？」「！」和句子中間的標點不動。
    static func joined(_ sentences: [String], partial: String = "") -> String {
        (sentences + [partial]).reduce(into: "") { text, sentence in
            let next = bare(sentence)
            text += gap(text, next) + next
        }
    }

    /// 兩邊都是英文或數字才空一格，免得黏成一個字。
    static func gap(_ before: String, _ after: String) -> String {
        guard let last = before.last, let first = after.first, last.isASCII, first.isASCII else { return "" }
        return (last.isLetter || last.isNumber || "?!.".contains(last)) && (first.isLetter || first.isNumber) ? " " : ""
    }

    private static func bare(_ sentence: String) -> String {
        let marks = CharacterSet(charactersIn: "。．，、,").union(.whitespacesAndNewlines)
        var text = sentence.trimmingCharacters(in: marks)
        // 英文句點。「p.m.」這種縮寫不算
        if text.last == ".", let last = text.dropLast().last,
           last.isNumber || last.isLetter && text.dropLast(2).last != "." { text.removeLast() }
        return text
    }
}

/// 聆聽中按了刪除、標點或換行。鍵盤改好輸入框之後，告訴錄音的那一邊。
struct SpokenEdit: Codable, Equatable {
    var number: Int            // 這一句的第幾次
    var mark = ""              // 加上的標點或換行；空的就是刪除
    var kept = ""              // 刪完之後，這一句留在輸入框裡的字
    var cuts = false           // 畫面上有新講的字：以這一刻為界，之前講的只留畫面上的
    var before: String?        // 連講話前就有的字也刪了：游標前剩下什麼，給整理參考
}

/// 聆聽中手動改過的一句話。改過的部分就定下來，之後講的接在後面。
struct SpokenText {
    struct Line: Equatable {
        var raw = ""           // 辨識服務的原文，交給 AI 整理
        var text = ""          // 轉好繁體，畫面上的樣子
        var typed: [Int] = []  // 手動加的標點和換行，在 text 的第幾個字
    }
    /// 加了標點之後，標點前的最後幾個字還在等正式結果
    private struct Part { let id: Int; var raw: String, text: String; let mark: String; var done = false }

    /// 這三個連著按是換掉，不是再加一個
    static let marks: Set<Character> = ["，", "。", "？"]

    private var kept = Line()
    private var parts: [Part] = []
    private(set) var isEdited = false
    var isWaiting: Bool { !parts.isEmpty }

    /// 整句目前的樣子，raw 和 text 是還在聽的這一段。
    func line(raw: String, text: String) -> Line {
        var line = kept
        for part in parts { add(part.raw, part.text, mark: part.mark, to: &line) }
        add(raw, text, to: &line)
        return line
    }

    /// 刪除之後以輸入框為準：還沒出現的字不再補上。
    mutating func keep(_ shown: String, raw: String, text: String) {
        let all = line(raw: raw, text: text), old = Array(all.text), new = Array(shown)
        let same = all.raw.count == old.count && all.text.hasPrefix(shown)
        kept = Line(raw: same ? String(all.raw.prefix(new.count)) : shown, text: shown,
                    typed: all.typed.filter { $0 < new.count && new[$0] == old[$0] })
        parts = []
        isEdited = true
    }

    /// 加標點：這一段先照目前的字放著，正式結果到了再換，標點一直在它後面。
    mutating func close(_ id: Int, raw: String, text: String, mark: String) {
        isEdited = true
        parts.append(Part(id: id, raw: raw, text: text, mark: mark))
    }

    mutating func update(_ id: Int, raw: String, text: String, done: Bool) {
        guard let index = parts.firstIndex(where: { $0.id == id }) else { return }
        if !raw.isEmpty { (parts[index].raw, parts[index].text) = (raw, text) }
        parts[index].done = done
        while let first = parts.first, first.done {
            add(first.raw, first.text, mark: first.mark, to: &kept)
            parts.removeFirst()
        }
    }

    private func add(_ raw: String, _ text: String, mark: String = "", to line: inout Line) {
        line.raw += Pauses.gap(line.raw, raw) + raw
        line.text += Pauses.gap(line.text, text) + text
        guard let new = mark.first else { return }
        if Self.marks.contains(new) {
            if let last = line.raw.last, Self.marks.contains(last) { line.raw.removeLast() }
            if let last = line.text.last, Self.marks.contains(last) { line.text.removeLast() }
            line.typed.removeAll { $0 >= line.text.count }
        }
        line.typed.append(line.text.count)
        line.raw += mark
        line.text += mark
    }

    // MARK: - 整理之後

    /// 整理版要留住手動加的標點和換行：照前後的字找到同一個位置，放回去。
    /// 標點前面那一段整個被整理掉（例如只有「嗯」）就不留。
    static func keepTyped(_ refined: String, from line: Line) -> String {
        guard !line.typed.isEmpty else { return refined }
        let old = Array(line.text)
        var new = Array(refined)
        let a = letters(old), b = letters(new)
        var gone = Set<Int>(), added = Set<Int>()
        for change in b.map(\.letter).difference(from: a.map(\.letter)) {
            switch change {
            case .remove(let offset, _, _): gone.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        // 兩邊都有的字：第幾個對到整理版的哪個位置
        let pairs = Array(zip(a.indices.filter { !gone.contains($0) }, b.indices.filter { !added.contains($0) }.map { b[$0].place }))

        // 連在一起的（例如句號加換行）一起處理
        var groups: [(mark: String, letters: Int)] = []
        for place in line.typed where place < old.count {
            let count = a.prefix { $0.place < place }.count
            if let last = groups.last, last.letters == count { groups[groups.count - 1].mark.append(old[place]) }
            else { groups.append((String(old[place]), count)) }
        }
        let breaks: Set<Character> = ["，", "。", "、", "？", "！", "；", ",", "?", "!", "\n", " "]
        for (index, group) in groups.enumerated().reversed() {
            let from = index > 0 ? groups[index - 1].letters : 0
            if group.letters > from, !pairs.contains(where: { from..<group.letters ~= $0.0 }) { continue }
            let left = pairs.last { $0.0 < group.letters }, right = pairs.first { $0.0 >= group.letters }
            let start = left.map { $0.1 + 1 } ?? 0
            let end = group.letters == a.count ? new.count : right?.1 ?? new.count
            // 標點前後的字可能被改寫（三點半 → 3:30），挑靠近的那個標點換掉
            let isRewritten = left.map { $0.0 < group.letters - 1 } ?? false
            var spots = (start..<end).filter { breaks.contains(new[$0]) }
            if group.letters == a.count {
                spots = Array((start..<end).reversed().prefix { breaks.contains(new[$0]) })
            } else if let near = isRewritten ? spots.last : spots.first {
                spots = [near]
                while let more = spots.max(), more + 1 < end, breaks.contains(new[more + 1]) { spots.append(more + 1) }
                while let less = spots.min(), less > start, breaks.contains(new[less - 1]) { spots.append(less - 1) }
            }
            let at = spots.min() ?? (group.letters == a.count || isRewritten ? end : start)
            let asks = group.mark.hasPrefix("\n") ? new[at..<at + spots.count].filter { "？！?!".contains($0) } : []
            new.replaceSubrange(at..<at + spots.count, with: asks + Array(group.mark))
        }
        return String(new)
    }

    private static func letters(_ text: [Character]) -> [(place: Int, letter: Character)] {
        let plain = Array(Spelling.simplified(String(text)).lowercased())
        let same = plain.count == text.count ? plain : text
        return text.indices.filter { text[$0].isLetter || text[$0].isNumber }.map { ($0, same[$0]) }
    }
}
