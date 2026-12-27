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
        var tail = ""              // 全刪時，游標後面被刪掉的文字
        var after = ""             // 改完後游標後面的文字；前面什麼都沒有時，靠這個核對
        var raw = ""               // 這句的逐字稿，拿掉整句後可以放回
        var session = ""
        var seen: String?          // 有些 App 只給這一行的文字：改完後實際讀到的樣子
        var expected: String { base + inserted }
    }
    private struct Offer { let base: String, after: String, raw: String }

    private(set) var steps: [Step] = []
    private var offer: Offer?
    /// 正在全刪，這時不接受其他改動
    private(set) var isErasing = false
    /// 看得到的已經刪掉，還在看前面有沒有更多
    private(set) var isWatching = false
    /// 正在動游標看前面還有沒有字，這時的按鍵先排隊
    private(set) var isPeeking = false
    private var queue: [() -> Void] = []
    private var hurry = false              // 有人在等，別再等那麼久
    private var dried = false              // 看得到的字剛好被刪光，前面可能還有
    private var edits = 0                  // 每次改動加一；全刪等到一半，使用者做了別的事就停

    var canUndo: Bool { !steps.isEmpty && !isErasing }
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
    private var round = 0                  // 換輸入框就加一，還在跑的全刪會停下來
    private var travelled = 0              // 全刪時游標走了多遠，讀不到要走回去
    private var lag: TimeInterval = 0.05    // 全刪時，移動游標後多久才讀得到新的文字
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static let marks: Set<Character> = ["，", "。", "？"]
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
        guard !isErasing else { return }
        if isPeeking { return whenFree { [weak self] in self?.type(key) } }
        begin()
        let old = before()
        var step = Step(base: old, inserted: key, removed: field().selectedText ?? "", after: ahead)
        if step.removed.isEmpty, let new = key.first, Self.marks.contains(new), let last = old.last, Self.marks.contains(last) {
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
        guard !isErasing else { return }
        if isPeeking || dried && behind.isEmpty {
            queue.append { [weak self] in self?.delete(continuing: continuing) }
            if !isPeeking { Task { await peek() } }
            isPeeking = true
            return
        }
        var joins = continuing && deleting && !steps.isEmpty
        let wasPastEdge = pastEdge
        if !joins { begin() }
        pastEdge = false
        let selected = field().selectedText ?? ""
        var step = joins ? steps[steps.count - 1] : Step(base: before(), after: ahead)
        if joins, step.base.count < 20 {
            // 快刪到讀過的範圍了，再往前讀一段；剛刪完可能讀到舊的，接得上才用
            let got = behind
            if got.count > step.base.count, !stale.contains(got), got.hasSuffix(step.base) {
                if wasPastEdge {
                    // 上一下真的刪了讀不到的字，不知道是什麼：之前的都不能復原
                    begin()
                    steps = []
                    joins = false
                    step = Step(base: got, after: ahead)
                } else {
                    step.base = got
                }
            }
        }
        let old = step.base
        if !selected.isEmpty {
            step.removed = selected + step.removed
        } else if let last = step.base.popLast() {
            step.removed = String(last) + step.removed
        } else {
            // 照使用者的意思刪。真的有刪掉東西的話，核對時會對不上，就不能復原
            pastEdge = true
            field().deleteBackward()
            return
        }
        field().deleteBackward()
        if joins { steps.removeLast() }
        push(step, from: [old])
        deleting = true
        dried = step.base.isEmpty
    }

    /// 刪到一段的開頭時，系統手上沒有字，而且不會自己更新；游標往前動一格再回來，它才會給前一段。
    /// 回傳前面還有沒有字。limit 是等多久都沒動就當作已經在最前面；有別的按鍵或說話在排隊就不等那麼久。
    @discardableResult
    private func peek(_ limit: TimeInterval = 0.4) async -> Bool {
        isPeeking = true
        hurry = false
        dried = false
        let old = look, start = now
        field().adjustTextPosition(byCharacterOffset: -1)   // 已經在最前面的話，游標不會動
        while look == old, now - start < (hurry ? min(limit, 0.25) : limit) { try? await Task.sleep(for: .milliseconds(12)) }
        let more = look != old
        if more {
            field().adjustTextPosition(byCharacterOffset: 1)
            _ = await settled(0.4, steady: 2) { $0.after == old.after && !$0.before.isEmpty }
        }
        isPeeking = false
        let waiting = queue
        queue = []
        waiting.forEach { $0() }
        return more
    }

    /// 游標正在動的話，等它回來再做。
    func whenFree(_ action: @escaping () -> Void) {
        guard isPeeking else { return action() }
        hurry = true
        queue.append(action)
    }

    /// 講進去的一句。
    func record(base: String, replaced: String, inserted: String, raw: String, session: String) {
        begin()
        push(Step(base: base, inserted: inserted, removed: replaced, after: ahead, raw: raw == inserted ? "" : raw, session: session),
             from: [base + raw])
    }

    /// 上一句的整理版晚到，已經換進輸入框：後面每一步的前文都跟著變。
    func refined(session: String, text: String) {
        // 晚到的整理版已經換進輸入框，記錄也要跟著換
        guard !session.isEmpty, let index = steps.firstIndex(where: { $0.session == session }) else { return }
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
        edits += 1
        guard offer != nil else { return }
        offer = nil
        onChange()
    }

    private func begin() {
        edits += 1
        deleting = false
        pastEdge = false
        offer = nil
        waitingUndos = 0
    }

    private func push(_ step: Step, from old: [String]) {
        steps.append(step)
        if steps.count > Self.limit { steps.removeFirst() }
        edited(to: step.expected, from: old)
        onChange()
    }

    // MARK: - 復原

    static var debug = ""   // TEMP
    /// 換輸入框、收鍵盤，或文字已經不是自己改完的樣子。
    func clear() {
        round += 1
        queue = []
        dried = false
        steps = []
        offer = nil
        waitingUndos = 0
        deleting = false
        mismatchSince = nil
        onChange()
    }

    /// 沒在聽寫時定期看一下，對不上就把復原鍵變灰。
    func check() {
        guard !isErasing, !isPeeking, !isWatching, waitingUndos == 0, now - editedAt > 0.3, let expected = steps.last?.expected ?? offer?.base else { return }
        if matches(expected, after: steps.last?.after ?? offer?.after ?? "", seen: steps.last?.seen) { return mismatchSince = nil }
        if learn() { return }
        let since = mismatchSince ?? now
        mismatchSince = since
        if now - since > 0.6 {
            Self.debug += "[check 預期=\(expected.suffix(12).debugDescription) 後=\((steps.last?.after ?? "").prefix(12).debugDescription) seen=\(steps.last?.seen?.suffix(12).debugDescription ?? "nil") 實際=\(look) 編號同=\(documentID() == document) 過\(now - editedAt)]"
            clear()
        }
    }

    /// 剛改完，系統只給一小段（常常只有這一句）：記下來，之後拿這個核對。
    private func learn() -> Bool {
        let got = behind
        guard let step = steps.last, step.seen == nil, now - editedAt < 1.2, documentID() == document, field().hasText,
              step.expected.hasSuffix(got), !got.isEmpty || step.expected.hasSuffix("\n") else { return false }
        steps[steps.count - 1].seen = got
        return true
    }

    /// 輸入框被別人改過。空的輸入框看不出是不是換了對話，只要不是自己改的就不再復原。
    func hostChanged() {
        guard !isErasing, !isWatching, now - editedAt > grace, behind.isEmpty, ahead.isEmpty, canUndo || canPutBack else { return }
        Self.debug += "[host 過\(now - editedAt) grace \(grace)]"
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
        edits += 1
        guard matches(step.expected, after: step.after, seen: step.seen) || learn() else {
            guard now < deadline else {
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
        if !(step.removed + step.tail).isEmpty { field().insertText(step.removed + step.tail) }
        if !step.tail.isEmpty { field().adjustTextPosition(byCharacterOffset: -step.tail.utf16.count) }
        offer = step.raw.isEmpty ? nil : Offer(base: step.base + step.removed, after: step.after, raw: step.raw)
        edited(to: step.base + step.removed, from: [step.expected, step.base])
        waitingUndos -= 1
        onSaid(step.session.isEmpty ? "已復原" : "已拿掉這句")
        onChange()
        if waitingUndos > 0 { tryUndo(until: now + 0.4) }
    }

    func putBack() {
        guard !isErasing, !isPeeking, let offer else { return }
        guard same(offer.base, before()), documentID() == document else {
            clear()
            return onProblem("文字改過了，沒辦法放回")
        }
        begin()
        field().insertText(offer.raw)
        push(Step(base: offer.base, inserted: offer.raw, after: offer.after, session: "放回"), from: [offer.base])
        onSaid("已放回逐字稿")
    }

    // MARK: - 全刪

    /// 看得到的馬上刪，短句一下就清空，也馬上能復原。系統要過一會兒才會給更前面的字，
    /// 等到了就把剩下的整篇讀完、對過再刪；讀不到的不刪。
    func eraseAll() {
        guard !isErasing else { return }
        if isPeeking { return queue.append { [weak self] in self?.eraseAll() } }
        if field().selectedText?.isEmpty == false { delete(continuing: false) }
        let joins = deleting && !steps.isEmpty
        let first = joins ? steps[steps.count - 1].removed : ""
        if !joins { begin() }
        var shown = behind
        if shown.first == "\u{FFFD}" { shown.removeFirst() }
        for _ in shown { field().deleteBackward() }
        if joins { steps.removeLast() }
        if !(shown + first).isEmpty { push(Step(base: "", removed: shown + first, after: ahead), from: [shown]) }
        deleting = false

        edits += 1
        let mine = edits, round = round, nothingYet = shown.isEmpty && !joins
        if nothingYet, !field().hasText { return }
        isWatching = true
        Task { @MainActor in
            // 使用者已經做了別的事，就停在這裡
            let wanted = { @MainActor in self.edits == mine && self.round == round }
            defer { self.isWatching = false }
            if !nothingYet, self.look == Look(before: "", after: "") {
                let more = await self.peek(0.4 + 0.015 * Double(shown.count))
                guard wanted() else { return }
                // 有些 App 不給別行的字，但會說輸入框裡還有字
                guard more || self.field().hasText else { return self.onSaid("已全部刪除") }
            }

            self.isErasing = true
            self.onChange()
            _ = await self.settled(2, steady: 12) { _ in true }   // 等剛才刪的真的生效，不能拿刪到一半的樣子往下讀
            let place = self.look
            self.travelled = 0
            let rest = await self.eraseRest(while: wanted)
            let found = !(rest.head + rest.tail).isEmpty
            if !found, wanted(), self.look != place {
                self.field().adjustTextPosition(byCharacterOffset: -self.travelled)
                _ = await self.settled(0.5) { $0 == place }
            }
            self.isErasing = false
            guard wanted() else { return self.onChange() }
            if !(shown + first).isEmpty { self.steps.removeLast() }
            if found || !(shown + first).isEmpty {
                Self.debug += "[push \(self.look) complete \(rest.complete)]"
                self.push(Step(base: rest.complete ? "" : self.behind, removed: rest.head + shown + first, tail: rest.tail, after: self.ahead), from: [])
                self.grace = 0.7 + min(10, 0.02 * Double(rest.head.count + rest.tail.count))
            }
            self.onChange()
            if rest.complete { self.onSaid("已全部刪除") } else { self.onProblem("有些字讀不到，沒有刪") }
        }
    }

    /// 系統的行為（在模擬器量的）：剛移動或刪除完，先用手上的片段推測，推測不到就回報沒有字，
    /// 幾十毫秒後才換成真的。後面的文字只給到這一句，結尾的換行不給。有些 App 連前面也只給這一行。
    private struct Look: Equatable { var before: String, after: String }
    private enum Move { case seen, unsure, wrong }   // unsure：前後看起來都沒變
    private var look: Look { Look(before: behind, after: ahead) }
    private static let blankLines = 6                // 前後都看不到字時，最多往外找幾行

    /// 走到最後面，往前讀到開頭，再回到最後面，核對過才刪。
    private func eraseRest(while wanted: @escaping @MainActor () -> Bool) async -> (head: String, tail: String, complete: Bool) {
        let nothing = ("", "", false)
        let start = now
        let going = { @MainActor in wanted() && self.now - start < 20 }
        guard field().hasText else { return ("", "", true) }
        lag = 0.05

        // 記住游標旁邊的文字，之後才知道要放回哪裡
        var beside = look, stepped = false
        let atEnd: Bool
        if beside.after.isEmpty, let last = beside.before.last, last != "\n" {
            stepped = await step(1)
            atEnd = !stepped
        } else {
            atEnd = false
        }
        if !atEnd {
            if stepped { beside = look }
            guard let near = await readBack(known: beside.after, enough: 80, while: going) else { return nothing }
            if !near.text.isEmpty { beside.before = near.text }
            if near.text.isEmpty, beside == Look(before: "", after: "") {
                // 前面看不到，後面也往外找幾行；還是沒有就是這個 App 不給文字，走回去、不刪
                var tries = 0, found = false
                while !found, tries < Self.blankLines * 2 {
                    tries += 1
                    found = await move(1) == .seen
                }
                guard found else {
                    travelled = Self.blankLines   // 往前那幾步原本就走不動
                    return nothing
                }
            }
            await goToEnd(while: going)
        }
        _ = await settled(0.3, steady: 8) { _ in true }

        guard let (read, blank) = await readBack(known: "", while: going) else { return nothing }
        var text = read, passed = 0
        if blank, wanted() {
            // 開頭可能有幾行看不到的空行：往後數到有字的地方，才知道有幾個換行
            var count = 0, found = false
            while !found, count < Self.blankLines * 2 {
                count += 1
                found = await move(1) == .seen
            }
            if found {
                _ = await settled(0.05) { !$0.before.isEmpty }
                let breaks = (behind.last ?? "\n") == "\n" ? count : count - 1
                text = String(repeating: "\n", count: max(0, breaks - text.prefix { $0 == "\n" }.count)) + text
                passed = count
            }
        }
        let whole = Array(text)
        guard !whole.isEmpty, wanted() else { return nothing }
        let rest = String(whole.dropFirst(passed)).utf16.count
        if rest > 0 { _ = await move(rest) { self.fits(text, before: $0.before) } }
        guard await settled(0.5, steady: 3, { self.fits(text, before: $0.before) }), wanted() else { return nothing }

        var place = whole.count
        if !atEnd, let found = (0...whole.count).reversed().first(where: {
            // 先比緊鄰的那個字，長文章才不會比太久
            ($0 == 0 ? beside.before.isEmpty : beside.before.isEmpty || whole[$0 - 1] == beside.before.last)
            && fits(String(whole[..<$0].suffix(400)), before: beside.before) && fits(String(whole[$0...].prefix(400)), after: beside.after)
        }) {
            place = max(0, stepped ? found - 1 : found)
        }

        // 整篇都對過了，一次刪完，只先留開頭第一個看得到的字當記號：看到它才知道前面送出的都刪完了
        let home = documentID()
        let sign = (whole.firstIndex { $0 != "\n" } ?? -1) + 1
        var kept = whole.count
        while kept > sign, wanted(), documentID() == home {
            let count = min(kept - sign, 100)
            for _ in 0..<count { field().deleteBackward() }
            kept -= count
            try? await Task.sleep(for: .milliseconds(12))
        }
        guard wanted(), documentID() == home, kept == sign else { return (String(whole[..<place]), String(whole[place...]), false) }
        if sign > 0 {
            let mark = whole[sign - 1], before = String(whole[..<(sign - 1)])
            field().adjustTextPosition(byCharacterOffset: -String(mark).utf16.count)
            let done = await settled(0.5 + 0.03 * Double(whole.count)) { $0.after.first == mark && self.fits(before, before: $0.before) }
            field().adjustTextPosition(byCharacterOffset: String(mark).utf16.count)
            if done {
                _ = await settled(0.5) { $0.before.last == mark }
                for _ in 0..<sign { field().deleteBackward() }
                kept = 0
                _ = await settled(0.6, steady: 4) { $0 == Look(before: "", after: "") }
            } else if let left = await readBack(known: "", while: wanted), text.hasPrefix(left.text) {
                // 有的字要刪兩下才會消失：剩下的不算刪掉
                kept = left.text.count
                _ = await move(left.text.utf16.count)
            }
        }
        let cut = max(place, kept)
        return (String(whole[min(place, kept)..<place]), String(whole[cut...]), kept == 0)
    }

    /// 往前一直讀到開頭，只移動游標。blank 是開頭前面可能還有看不到的空行。
    private func readBack(known: String, enough: Int = .max, while going: @MainActor () -> Bool) async -> (text: String, blank: Bool)? {
        var text = ""
        while going(), text.count < enough {
            if behind.isEmpty { _ = await settled(max(0.15, lag * 4)) { !$0.before.isEmpty } }
            var near = behind
            if near.first == "\u{FFFD}" { near.removeFirst() }   // 剛好切在表情符號中間，留給下一段
            if !near.isEmpty {
                text = near + text
                let whole = String(text.prefix(400)) + (text.count < 400 ? known : "")
                let result = await move(-near.utf16.count) { self.fits(whole, after: $0.after) }
                guard result != .wrong, fits(whole, after: ahead) else { return nil }
                continue
            }
            let blind = ahead.isEmpty || ahead.first == "\n"
            var steps = 0, result = Move.unsure
            while result == .unsure, steps < (blind ? Self.blankLines : 1) {
                steps += 1
                result = await move(-1)
            }
            if result == .unsure { return (text, blind) }
            _ = await settled(0.05) { !$0.after.isEmpty }
            text = String(ahead.first ?? "\n") + String(repeating: "\n", count: steps - 1) + text
        }
        return (text, false)
    }

    /// 大步往後走；走過頭有的 App 停在最後，有的不動，所以越走越小步，直到一格也走不動。
    private func goToEnd(while going: @MainActor () -> Bool) async {
        var jump = 200, blanks = 0
        while going() {
            let seen = look, near = seen.after.utf16.count
            if near > 0 || blanks == 0 && jump > 1 {
                if await step(max(near, jump)) { continue }
                if near > 0, jump <= near { return }
            }
            if await step(1) {
                jump = max(1, jump / 10)
                blanks = 0
                continue
            }
            blanks += 1
            let blind = seen.before.isEmpty || seen.before.last == "\n"
            if blanks >= (blind ? Self.blankLines : 1) { return }
        }
    }

    /// 走一步，等畫面真的停下來，回傳有沒有動。
    private func step(_ offset: Int) async -> Bool {
        let old = look
        travelled += offset
        field().adjustTextPosition(byCharacterOffset: offset)
        if await settled(min(0.5, max(0.15, lag * 4)), { $0 != old }) { _ = await settled(0.4, steady: 9) { _ in true } }
        return look != old
    }

    private func move(_ offset: Int, _ fine: (Look) -> Bool = { _ in true }) async -> Move {
        let old = look, start = now
        travelled += offset
        field().adjustTextPosition(byCharacterOffset: offset)
        if await settled(min(0.5, max(0.15, lag * 4)), { $0 != old && fine($0) }) {
            lag = now - start
            return .seen
        }
        return look == old ? .unsure : .wrong
    }

    /// 讀到的和已知的文字接得上：看得到的部分一樣；什麼都看不到，就只能是隔著換行。
    private func fits(_ known: String, before got: String) -> Bool {
        got.isEmpty ? known.isEmpty || known.last == "\n" : !known.isEmpty && (known.hasSuffix(got) || got.hasSuffix(known))
    }

    private func fits(_ known: String, after got: String) -> Bool {
        got.isEmpty ? known.isEmpty || known.first == "\n" : !known.isEmpty && (known.hasPrefix(got) || got.hasPrefix(known))
    }

    /// 等看到的文字符合條件，而且接下來 steady 次都一樣，才算系統更新完了。
    private func settled(_ limit: TimeInterval, steady: Int = 1, _ wanted: (Look) -> Bool) async -> Bool {
        let deadline = now + limit
        var last: Look?, repeats = 0
        while true {
            let got = look
            if wanted(got) {
                repeats = got == last ? repeats + 1 : 0
                if repeats >= steady { return true }
                last = got
            } else {
                last = nil
            }
            guard now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(12))
        }
    }
}
