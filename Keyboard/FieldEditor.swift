import UIKit

/// 鍵盤自己改過的字：標點、換行、刪除、講進去的句子。每次改動記一步，可以一步步退回。
///
/// 鍵盤看不到整個輸入框，只能問系統「游標前後有什麼」，而且剛改完那一下拿到的可能還是舊的。
/// 所以退回之前一定先核對游標前的文字，還是自己改完的樣子才動手；對不上就放棄，不猜。
@MainActor
final class FieldEditor {
    struct Step {
        var base: String           // 這次改動沒碰到的部分：游標前、系統給得到的文字
        var inserted = ""
        var removed = ""
        var after = ""             // 改完後游標後面的文字；前面什麼都沒有時，靠這個核對
        var raw = ""               // 這句的逐字稿，拿掉整句後可以放回
        var session = ""
        var seen: String?          // 有些 App 只給這一行的文字：改完後實際讀到的樣子
        var expected: String { base + inserted }

        /// 接著做的那一步併進來，變成一次退回。
        func merged(_ next: Step) -> Step {
            var all = self
            let own = min(inserted.count, next.removed.count)   // 先刪到的是自己加的字，再來才是前面的
            all.inserted = inserted.dropLast(own) + next.inserted
            all.removed = next.removed.dropLast(own) + removed
            if own == inserted.count { all.base = next.base }
            all.seen = nil
            return all
        }
    }
    private struct Offer { let base: String, after: String, raw: String }

    private(set) var steps: [Step] = []
    private var offer: Offer?
    /// 正在動游標看前面還有沒有字，這時的按鍵先排隊
    private(set) var isPeeking = false
    private var queue: [() -> Void] = []
    private var hurry = false              // 有人在等，別再等那麼久
    private var dried = false              // 看得到的字剛好被刪光，前面可能還有
    private var top = false                // 看過了，前面沒有字，或這個 App 不給
    private var holding = false            // 這一輪已經開始連刪
    private var guesses = false            // 系統用手上的字推測刪完的樣子，刪光後要動游標才會給前面的字
    private var gone: [Character] = []     // 剛刪掉、App 可能還沒處理完的字，照原本的順序
    private var found: String?             // 往前看到的字，或正在講的這句，給下一次改動當前文
    private var start: Int?                // 正在講的這一句從第幾步開始
    private var blind = false              // 正在講，而且這個 App 不給文字：只動自己寫進去的字，也不移動游標

    var canUndo: Bool { !steps.isEmpty }
    var canPutBack: Bool { offer != nil }
    var onChange: () -> Void = {}
    var onSaid: (String) -> Void = { _ in }       // 只用念的
    var onProblem: (String) -> Void = { _ in }    // 要看得到

    private let field: () -> UITextDocumentProxy
    private let documentID: () -> UUID?
    private var document: UUID?

    private var editedAt: TimeInterval = 0
    private var grace: TimeInterval = 0.7  // 改完之後多久內的通知算自己造成的；一次刪很多字，通知會晚到
    private var model = ""                 // 剛改完，游標前應該是什麼
    private var stale: Set<String> = []    // 改之前的樣子；讀到這些代表系統還沒更新
    private var deleting = false           // 最後一步是同一輪的連續刪除
    private var pastEdge = false           // 上一下刪在讀不到字的地方，可能刪了換行，也可能沒東西可刪
    private var waitingUndos = 0
    private var mismatchSince: TimeInterval?
    private var round = 0                  // 換輸入框就加一，還在往前看的會停下來
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static let limit = 30

    init(field: @escaping () -> UITextDocumentProxy, documentID: @escaping () -> UUID?) {
        self.field = field
        self.documentID = documentID
    }

    // MARK: - 讀輸入框

    private var behind: String { field().documentContextBeforeInput ?? "" }
    private var ahead: String { field().documentContextAfterInput ?? "" }

    /// 游標前的文字。剛改完、系統還沒更新時，用自己記的。
    private func before() -> String {
        let got = behind
        return now - editedAt < 0.4 && got != model && stale.contains(got) && documentID() == document ? model : got
    }

    private func edited(to text: String, from old: [String]) {
        if now - editedAt > 0.4 { stale = [] } else { stale.insert(model) }
        stale.formUnion(old)
        stale.remove(text)
        model = text
        editedAt = now
        grace = 0.7
        document = documentID()
        mismatchSince = nil
    }

    /// 完全一樣，或兩邊都看得到至少 40 個字而且一樣（系統每次給的長度不一定相同）。
    private func same(_ expected: String, _ got: String) -> Bool {
        if expected == got { return true }
        let count = min(expected.count, got.count)
        return count >= 40 && expected.suffix(count) == got.suffix(count)
    }

    private func matches(_ expected: String, after: String, seen: String? = nil) -> Bool {
        let got = behind
        guard same(expected, got) || seen == got else { return false }
        if got.isEmpty, ahead.prefix(40) != after.prefix(40) { return false }
        if let id = documentID(), let document, id != document {
            // 編號變了也可能還是同一個輸入框，但要有夠長的相同文字才算
            guard got.count >= 8 else { return false }
            self.document = id
        }
        return true
    }

    // MARK: - 改字

    func type(_ key: String) {
        if isPeeking { return whenFree { [weak self] in self?.type(key) } }
        let known = found
        begin()
        let old = known ?? before()
        var step = Step(base: old, inserted: key, removed: field().selectedText ?? "", after: ahead)
        if step.removed.isEmpty, let new = key.first, SpokenText.marks.contains(new), let last = old.last, SpokenText.marks.contains(last) {
            guard last != new else { return }
            field().deleteBackward()
            step.base.removeLast()
            step.removed = String(last)
        }
        field().insertText(key)
        push(step, from: [old, step.base])
    }

    /// continuing：和上一下是同一輪（連點或按住），復原時一次退回。
    func delete(continuing: Bool) {
        if isPeeking || dried && behind.isEmpty && !blind {
            queue.append { [weak self] in self?.delete(continuing: continuing) }
            if !isPeeking { Task { await peek() } }
            isPeeking = true
            return
        }
        var joins = continuing && deleting && !steps.isEmpty
        let wasPastEdge = pastEdge
        let known = found
        if !joins { begin() }
        found = nil
        pastEdge = false
        top = false
        holding = false
        let selected = field().selectedText ?? ""
        var step = joins ? steps[steps.count - 1] : Step(base: known ?? before(), after: ahead)
        step.seen = nil
        if joins, step.base.count < 20 {
            // 快刪到讀過的範圍了，再往前讀一段；剛刪完可能讀到舊的，接得上才用
            let got = behind
            if got.count > step.base.count, !stale.contains(got), got.hasSuffix(step.base), !isHalfway(got) {
                if wasPastEdge {
                    // 上一下真的刪了讀不到的字，不知道是什麼：之前的都不能復原
                    begin()
                    steps = []
                    if start != nil { start = 0 }
                    joins = false
                    step = Step(base: got, after: ahead)
                } else {
                    step.base = got
                    gone = []
                }
            }
        }
        let old = step.base
        if !selected.isEmpty {
            step.removed = selected + step.removed
        } else if let last = step.base.popLast() {
            step.removed = String(last) + step.removed
            gone.insert(last, at: 0)
        } else {
            // 照使用者的意思刪。真的有刪掉東西的話，核對時會對不上，就不能復原
            pastEdge = true
            field().deleteBackward()
            return
        }
        let shown = behind
        field().deleteBackward()
        noticeGuess(from: shown, to: step.base)
        if joins { steps.removeLast() }
        push(step, from: [old])
        deleting = true
        dried = step.base.isEmpty
    }

    // MARK: - 按住連刪

    /// 按住時每 0.07 秒叫一次：先一次一字，fast 之後一次一小段。只刪確實讀到的字；
    /// App 還沒更新就等下一次，前面還有沒有字不確定也先停。和按下那一字算同一步。
    func hold(fast: Bool) {
        guard !isPeeking else { return }
        guard deleting, var step = steps.last else {
            if pastEdge, !behind.isEmpty { delete(continuing: false) }
            return
        }
        if blind { top = true }
        guard !(top && step.base.isEmpty) else { return }
        step.seen = nil
        if !holding { step.base = clean(step.base) }
        holding = true
        let got = clean(behind)
        if !step.base.isEmpty, got.count > step.base.count, got.hasSuffix(step.base), !isHalfway(got) {
            step.base = got
            gone = []
        }
        guard Self.sameTail(got, step.base) else { return }

        let old = step.base
        let count = min(fast && !blind ? Self.piece(old) : 1, old.count - (top ? 0 : sign(old)))
        if count > 0 {
            let shown = behind
            for _ in 0..<count { field().deleteBackward() }
            noticeGuess(from: shown, to: String(old.dropLast(count)))
            gone = Array((Array(old.suffix(count)) + gone).prefix(300))
            step.removed = old.suffix(count) + step.removed
            step.base.removeLast(count)
            steps.removeLast()
            push(step, from: [old])
            deleting = true
            grace = 0.7 + min(4, 0.01 * Double(step.removed.count))
        } else {
            steps[steps.count - 1] = step
        }
        dried = false
        if !top, step.base.count <= sign(step.base) {
            isPeeking = true
            Task { await peek() }
        }
    }

    /// 一小段：結尾的標點和空白，加上前面到下一個標點為止的字，最多 10 個。
    private static func piece(_ text: String) -> Int {
        let breaks = { (one: Character) in one.isWhitespace || one.isPunctuation }
        var count = 0
        let near = Array(text.suffix(10).reversed())
        while count < near.count, breaks(near[count]) { count += 1 }
        while count < near.count, !breaks(near[count]) { count += 1 }
        return count
    }

    /// 刪除一送出，讀到的就已經是刪完的樣子：是系統推測的，不是 App 給的。
    private func noticeGuess(from old: String, to base: String) {
        let got = behind
        guesses = got != old && (got.isEmpty ? base.isEmpty : Self.sameTail(clean(got), base))
    }

    /// 不推測的話，開頭到第一個看得到的字先留著當記號：往前看的時候，靠它確認 App 真的刪完了。
    private func sign(_ text: String) -> Int {
        guard !guesses else { return 0 }
        guard let index = text.firstIndex(where: { $0 != "\n" }) else { return text.count }
        return text.distance(from: text.startIndex, to: index) + 1
    }

    /// 系統給的長度有上限，開頭可能剛好切在表情符號中間：不確定的那個字不用。
    private func clean(_ got: String) -> String {
        guard let first = got.first else { return got }
        return first == "\u{FFFD}" || got.utf16.count >= 20 && first.utf16.count > 1 ? String(got.dropFirst()) : got
    }

    /// 比較短的那個是不是另一個的結尾
    private static func sameTail(_ one: String, _ two: String) -> Bool { one.hasSuffix(two) || two.hasSuffix(one) }

    /// 讀到的是不是刪到一半的樣子：剛刪的字還有幾個在。
    private func isHalfway(_ got: String) -> Bool {
        guard deleting, !gone.isEmpty, let base = steps.last?.base, let last = got.last else { return false }
        for count in 1...gone.count where gone[count - 1] == last {
            if Self.sameTail(got, base + String(gone.prefix(count))) { return true }
        }
        return false
    }

    /// 刪到看得到的盡頭時，系統不會自己給更前面的字；游標往前動一下再回來，它才會給。
    private func peek() async {
        isPeeking = true
        hurry = false
        dried = false
        let mine = round
        let more = await readEarlier(while: { self.round == mine })
        if round == mine {
            if let more {
                gone = []
                if deleting, !steps.isEmpty {
                    steps[steps.count - 1].base = more
                    steps[steps.count - 1].seen = nil
                    edited(to: more, from: [])
                }
                found = more
            } else {
                top = true
            }
        }
        isPeeking = false
        let waiting = queue
        queue = []
        waiting.forEach { $0() }
        found = nil
        onChange()
    }

    private struct Look: Equatable { var before: String, after: String }
    private var look: Look { Look(before: behind, after: ahead) }
    private static let blankLines = 6      // 有些 App 只給這一行：碰到空行，最多往前找幾行

    /// 回傳游標前面的文字，nil 是前面沒有了，或不確定。
    /// 系統會先用手上的字推測，而且游標走出手上的字，它才會去拿新的；所以推測的那種先刪光再動一格，看到新的字就是真的。
    /// 不推測的 App 靠記號：刪字不會改到游標後面，「記號跑到游標後面」就代表前面送出的刪除都處理完了。
    private func readEarlier(while going: @escaping @MainActor () -> Bool) async -> String? {
        let sign = deleting ? steps.last?.base ?? "" : ""
        let beside = ahead
        let limit = 0.4 + (sign.isEmpty ? 0.015 * Double(gone.count) : 0.004 * Double(min(gone.count, 100)))
        // 看到的比知道的多，卻分不出是不是刪到一半：先等它停下來
        if !gone.isEmpty, sign.isEmpty || behind.count > sign.count { await still() }
        guard going() else { return nil }
        let old = look
        var lines = 0

        guard let first = sign.first else {
            let news = { @MainActor in
                let got = self.look
                if got.after == beside, !got.after.isEmpty || got.before.isEmpty { return false }
                return self.guesses && old.before.isEmpty || !self.isHalfway(got.before)
            }
            var isNew = false
            while !isNew, going(), lines < (guesses ? 1 : Self.blankLines), guesses || look == old {
                lines += 1
                move(-1)
                isNew = await wait(lines == 1 ? limit : 0.15, news)
                // 看起來像刪到一半：等它停下來再看一次
                if isNew, isHalfway(behind) {
                    await still(for: 0.08)
                    isNew = news()
                }
            }
            guard going() else { return nil }
            let there = look
            if isNew || there != old { move(lines) }
            if isNew {
                let passed = there.after.first
                if let passed, passed == "\u{FFFD}" || passed.unicodeScalars.count > 1 || there.before.last == "\u{FFFD}" {
                    // 剛好停在表情符號中間：回來之後再讀
                    await wait(0.4) { !self.behind.isEmpty && self.behind.last != "\u{FFFD}" && self.behind != there.before }
                    return behind.last == "\u{FFFD}" || behind.isEmpty ? nil : clean(behind)
                }
                let base = clean(there.before) + (passed.map { String($0) } ?? String(repeating: "\n", count: lines))
                await wait(0.25) { !self.guesses || self.behind.count >= base.count && self.behind.hasSuffix(base) }
                return base
            }
            // 刪到最前面了。游標後面明明有字卻讀不到的話，動一下讓系統更新，復原時才核對得起來
            if guesses, there == old, ahead.isEmpty, deleting, steps.last?.after.isEmpty == false {
                move(1)
                await wait(limit) { !self.behind.isEmpty }
                guard going() else { return nil }
                if behind == "\n" { return "\n" }   // 開頭是空行，剛才其實往前動了一格
                move(-1)
                await wait(0.4) { !self.ahead.isEmpty }
            }
            return nil
        }

        let isBreak = first == "\n"
        let passed = { @MainActor in self.ahead != beside && self.ahead.first == first }
        let news = { @MainActor in
            let got = self.behind
            if got.isEmpty { return false }
            if !isBreak { return passed() }
            return self.ahead.isEmpty && !Self.sameTail(got, sign) && !self.isHalfway(got)
        }
        move(-sign.utf16.count)
        var more: String?
        if isBreak {
            if await wait(limit, news) { more = behind }
        } else if await wait(limit, passed) {
            if await wait(0.05, news) { more = behind }
            let near = ahead
            while more == nil, lines < Self.blankLines, going() {
                lines += 1
                move(-1)
                if await wait(0.15, { !self.behind.isEmpty }) { more = behind }
            }
            if more == nil {
                for _ in 0..<lines where ahead != near && going() {
                    move(1)
                    await wait(0.15) { self.ahead == near }
                }
                lines = 0
            }
        }
        guard going() else { return nil }
        move(sign.utf16.count + lines)
        let all = more.map { clean($0) + String(repeating: "\n", count: lines) + sign }
        await wait(0.4) { self.ahead == beside && !self.behind.isEmpty && Self.sameTail(self.behind, all ?? sign) }
        return all
    }

    private func move(_ offset: Int) { field().adjustTextPosition(byCharacterOffset: offset) }

    /// 等到條件成立；有別的按鍵或說話在排隊就不等那麼久。
    @discardableResult
    private func wait(_ limit: TimeInterval, _ done: @MainActor () -> Bool) async -> Bool {
        let start = now
        while !done() {
            guard now - start < (hurry ? min(limit, 0.25) : limit) else { return false }
            try? await Task.sleep(for: .milliseconds(12))
        }
        return true
    }

    private func still(for quiet: TimeInterval = 0.25) async {
        let start = now
        var last = look, since = start
        while now - since < quiet, now - start < 6 {
            try? await Task.sleep(for: .milliseconds(12))
            if look != last {
                last = look
                since = now
            }
        }
    }

    /// 游標正在動的話，等它回來再做。
    func whenFree(_ action: @escaping () -> Void) {
        guard isPeeking else { return action() }
        hurry = true
        queue.append(action)
    }

    // MARK: - 正在講的這一句

    /// 從這裡開始講話。聆聽中改過的每一步最後會併成一步，講完按一次復原就回到開始講話前。
    func beginSentence() {
        start = steps.count
        blind = false
    }

    /// 聆聽中要改字之前：這一句目前在輸入框裡的樣子。
    func continueSentence(base: String, inserted: String, replaced: String, blind: Bool) {
        guard let start else { return }
        begin()
        steps.removeLast(steps.count - start)
        let step = Step(base: base, inserted: inserted, removed: replaced, after: ahead)
        steps.append(step)
        dried = false
        self.blind = blind
        edited(to: step.expected, from: [])
        found = step.expected
    }

    /// 這一句到目前為止：base 是講話前就有而且還在的字，removed 是講話前就有、被刪掉或換掉的字。
    var sentence: Step? {
        guard let start, steps.count > start else { return nil }
        return steps[(start + 1)...].reduce(steps[start]) { $0.merged($1) }
    }
    /// 剛才這一步加的標點或換行，nil 是刪除
    var typed: String? {
        guard let start, steps.count > start + 1, !deleting else { return nil }
        return steps.last?.inserted
    }
    var isDeleting: Bool { deleting }

    func endSentence() {
        if let all = sentence, let start {
            steps.removeLast(steps.count - start)
            if !(all.inserted + all.removed).isEmpty { steps.append(all) }
        }
        start = nil
        blind = false
        deleting = false
        found = nil
    }

    /// 講進去的一句。
    func record(base: String, replaced: String, inserted: String, raw: String, session: String) {
        if let start { steps.removeLast(steps.count - start) }
        start = nil
        blind = false
        begin()
        push(Step(base: base, inserted: inserted, removed: replaced, after: ahead, raw: raw == inserted ? "" : raw, session: session),
             from: [base + raw])
    }

    /// 上一句的整理版晚到，已經換進輸入框：後面每一步的前文都跟著變。
    func refined(session: String, text: String) {
        // 晚到的整理版已經換進輸入框，記錄也要跟著換
        guard !session.isEmpty, let index = steps.firstIndex(where: { $0.session == session }) else { return }
        if let start, let all = sentence {
            steps.replaceSubrange(start..., with: [all])
            deleting = false
        }
        steps[index].raw = steps[index].inserted
        steps[index].inserted = text
        steps[index].seen = nil
        for later in steps.indices.dropFirst(index + 1) {
            steps[later].base = steps[later - 1].expected
            steps[later].seen = nil
        }
    }

    /// 開始說話，「放回逐字稿」就收起來。
    func dropOffer() {
        guard offer != nil else { return }
        offer = nil
        onChange()
    }

    private func begin() {
        deleting = false
        pastEdge = false
        gone = []
        found = nil
        offer = nil
        waitingUndos = 0
    }

    private func push(_ step: Step, from old: [String]) {
        steps.append(step)
        if steps.count > Self.limit {
            steps.removeFirst()
            start = start.map { max(0, $0 - 1) }
        }
        edited(to: step.expected, from: old)
        onChange()
    }

    // MARK: - 復原

    /// 換輸入框、收鍵盤，或文字已經不是自己改完的樣子。
    func clear() {
        round += 1
        queue = []
        dried = false
        gone = []
        found = nil
        steps = []
        start = nil
        blind = false
        offer = nil
        waitingUndos = 0
        deleting = false
        mismatchSince = nil
        onChange()
    }

    /// 沒在聽寫時定期看一下，對不上就把復原鍵變灰。
    func check() {
        guard !isPeeking, waitingUndos == 0, now - editedAt > 0.3, let expected = steps.last?.expected ?? offer?.base else { return }
        if matches(expected, after: steps.last?.after ?? offer?.after ?? "", seen: steps.last?.seen) { return mismatchSince = nil }
        if learn() || isHalfway(behind) && now - editedAt < 8 { return }
        let since = mismatchSince ?? now
        mismatchSince = since
        if now - since > 0.6 { clear() }
    }

    /// 剛改完，系統只給一小段（常常只有這一句）：記下來，之後拿這個核對。
    private func learn() -> Bool {
        let got = behind
        guard let step = steps.last, step.seen == nil || deleting, now - editedAt < 1.2, documentID() == document, field().hasText else { return false }
        // 連刪停下來之後，系統可能又多給了前面的字
        if deleting, !step.base.isEmpty, got.count > step.base.count, got.hasSuffix(step.base), !isHalfway(got) {
            steps[steps.count - 1].base = got
            steps[steps.count - 1].seen = nil
            return true
        }
        guard step.expected.hasSuffix(got), !got.isEmpty || step.expected.hasSuffix("\n") else { return false }
        steps[steps.count - 1].seen = got
        return true
    }

    /// 輸入框被別人改過。空的輸入框看不出是不是換了對話，只要不是自己改的就不再復原。
    func hostChanged() {
        guard now - editedAt > grace, behind.isEmpty, ahead.isEmpty, canUndo || canPutBack else { return }
        clear()
    }

    func undo() {
        guard canUndo else { return }
        if isPeeking { return whenFree { [weak self] in self?.undo() } }
        waitingUndos += 1
        if waitingUndos == 1 { tryUndo(until: now + 0.4) }
    }

    private func tryUndo(until deadline: TimeInterval) {
        guard waitingUndos > 0, let step = steps.last else { return waitingUndos = 0 }
        guard matches(step.expected, after: step.after, seen: step.seen) || learn() else {
            guard now < deadline || isHalfway(behind) && now < deadline + 3 else {
                clear()
                return onProblem("文字改過了，沒辦法復原")
            }
            let round = round
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                guard let self, self.round == round else { return }
                self.tryUndo(until: deadline)
            }
            return
        }
        deleting = false
        steps.removeLast()
        for _ in step.inserted { field().deleteBackward() }
        if !step.removed.isEmpty { field().insertText(step.removed) }
        offer = step.raw.isEmpty ? nil : Offer(base: step.base + step.removed, after: step.after, raw: step.raw)
        edited(to: step.base + step.removed, from: [step.expected, step.base])
        waitingUndos -= 1
        onSaid(step.session.isEmpty ? "已復原" : "已拿掉這句")
        onChange()
        if waitingUndos > 0 { tryUndo(until: now + 0.4) }
    }

    func putBack() {
        guard !isPeeking, let offer else { return }
        guard same(offer.base, before()), documentID() == document else {
            clear()
            return onProblem("文字改過了，沒辦法放回")
        }
        begin()
        field().insertText(offer.raw)
        push(Step(base: offer.base, inserted: offer.raw, after: offer.after, session: "放回"), from: [offer.base])
        onSaid("已放回逐字稿")
    }
}
