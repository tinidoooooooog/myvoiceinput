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

    var canUndo: Bool { !steps.isEmpty && !isErasing }
    var canPutBack: Bool { offer != nil }
    var onChange: () -> Void = {}
    var onSaid: (String) -> Void = { _ in }       // 只用念的
    var onProblem: (String) -> Void = { _ in }    // 要看得到

    private let field: () -> UITextDocumentProxy
    private let documentID: () -> UUID?
    private var document: UUID?

    private var editedAt: TimeInterval = 0
    private var model = ""                 // 剛改完，游標前應該是什麼
    private var stale: Set<String> = []    // 改之前的樣子；讀到這些代表系統還沒更新
    private var deleting = false           // 最後一步是同一輪的連續刪除
    private var pastEdge = false           // 上一下刪在讀不到字的地方，可能刪了換行，也可能沒東西可刪
    private var waitingUndos = 0
    private var mismatchSince: TimeInterval?
    private var round = 0                  // 換輸入框就加一，還在跑的全刪會停下來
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
        guard offer != nil else { return }
        offer = nil
        onChange()
    }

    private func begin() {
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

    /// 換輸入框、收鍵盤，或文字已經不是自己改完的樣子。
    func clear() {
        round += 1
        steps = []
        offer = nil
        waitingUndos = 0
        deleting = false
        mismatchSince = nil
        onChange()
    }

    /// 沒在聽寫時定期看一下，對不上就把復原鍵變灰。
    func check() {
        guard !isErasing, waitingUndos == 0, now - editedAt > 0.3, let expected = steps.last?.expected ?? offer?.base else { return }
        if matches(expected, after: steps.last?.after ?? offer?.after ?? "", seen: steps.last?.seen) { return mismatchSince = nil }
        let got = behind
        if let step = steps.last, step.seen == nil, now - editedAt < 1.2, field().hasText, step.expected.hasSuffix(got),
           !got.isEmpty || step.expected.hasSuffix("\n") {
            steps[steps.count - 1].seen = got
            return
        }
        let since = mismatchSince ?? now
        mismatchSince = since
        if now - since > 0.6 { clear() }
    }

    /// 輸入框被別人改過。空的輸入框看不出是不是換了對話，只要不是自己改的就不再復原。
    func hostChanged() {
        guard !isErasing, now - editedAt > 0.7, behind.isEmpty, ahead.isEmpty, canUndo || canPutBack else { return }
        clear()
    }

    func undo() {
        guard canUndo else { return }
        waitingUndos += 1
        if waitingUndos == 1 { tryUndo(until: now + 0.4) }
    }

    private func tryUndo(until deadline: TimeInterval) {
        guard waitingUndos > 0, let step = steps.last else { return waitingUndos = 0 }
        guard matches(step.expected, after: step.after, seen: step.seen) else {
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
        guard !isErasing, let offer else { return }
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

    /// 一段一段讀出來再刪，讀到的都留著。讀不到的不刪。
    func eraseAll() {
        guard !isErasing else { return }
        let joins = deleting && !steps.isEmpty
        if !joins { begin() }
        isErasing = true
        onChange()
        let round = round
        Task { @MainActor in
            let first = joins ? steps[steps.count - 1].removed : ""
            if joins { _ = await self.settled(0.4) { $0 == self.model } }   // 等剛才那兩下生效
            let (head, tail, complete) = await self.erase { self.round == round }
            self.isErasing = false
            guard self.round == round else { return self.onChange() }
            self.deleting = false
            guard !(head + tail).isEmpty || !complete else { return self.onChange() }
            if joins { self.steps.removeLast() }
            if !(head + first + tail).isEmpty {
                self.push(Step(base: self.behind, removed: head + first, tail: tail, after: self.ahead), from: [])
            }
            self.onChange()
            if complete { self.onSaid("已全部刪除") } else { self.onProblem("有些字讀不到，沒有刪") }
        }
    }

    private func erase(while wanted: @escaping () -> Bool) async -> (head: String, tail: String, complete: Bool) {
        let deadline = now + 12
        func going() -> Bool { wanted() && now < deadline }
        var (head, ok) = await eraseBehind(going)
        var tail = ""
        while ok, going() {
            let next = ahead
            if !next.isEmpty {
                // 游標移到後面那段的尾端，再從那裡往回刪
                field().adjustTextPosition(byCharacterOffset: next.utf16.count)
                guard await settled(0.5, { !$0.isEmpty }) else { ok = false; break }
                let (text, fine) = await eraseBehind(going)
                // 有些 App 換位置後才看得到更前面的字，那些屬於游標前
                if text.hasSuffix(next) {
                    tail += next
                    head = text.dropLast(next.count) + head
                } else {
                    tail += text
                }
                ok = fine
            } else if field().hasText {
                // 有些 App 在空行的開頭看不到前後的換行：移動一格讀出來再刪
                if let hidden = await characterBehind() {
                    field().deleteBackward()
                    head = String(hidden) + head
                    _ = await settled(0.3) { !$0.isEmpty }
                    let (text, fine) = await eraseBehind(going)
                    head = text + head
                    ok = fine
                } else {
                    field().adjustTextPosition(byCharacterOffset: 1)
                    guard await settled(0.3, { !$0.isEmpty }) else { ok = false; break }
                    let (text, fine) = await eraseBehind(going)
                    tail += text
                    ok = fine
                }
            } else {
                return (head, tail, true)
            }
        }
        return (head, tail, false)
    }

    /// 刪到游標前讀不到東西為止。回傳刪掉的字，以及過程有沒有對不上。
    private func eraseBehind(_ going: @escaping () -> Bool) async -> (String, Bool) {
        var erased = ""
        while going() {
            let seen = behind
            guard !seen.isEmpty else { return (erased, true) }
            // 留幾個字不刪：下一次讀的時候對得上，才知道剛才刪的就是讀到的那些
            let count = seen.count > 16 ? min(seen.count - 8, 200) : seen.count
            let kept = String(seen.dropLast(count).suffix(8))
            for _ in 0..<count { field().deleteBackward() }
            erased = seen.suffix(count) + erased
            guard await settled(0.8, steady: Set(kept).count < 3 ? 6 : 1, { $0 != seen && $0.hasSuffix(kept) }) else { return (erased, false) }
        }
        return (erased, false)
    }

    /// 游標前那一個字；移過去從後面讀，讀完移回來。
    private func characterBehind() async -> Character? {
        let old = ahead
        field().adjustTextPosition(byCharacterOffset: -1)
        guard await settled(0.3, { _ in self.ahead != old }), let found = ahead.first else { return nil }
        field().adjustTextPosition(byCharacterOffset: 1)
        _ = await settled(0.3) { _ in self.ahead == old }
        return found
    }

    /// 等游標前的文字符合條件，而且接下來還是一樣，才算系統更新完了。
    /// steady 是要再看幾次；整串都是同一個字時，刪到一半看起來也一樣，要多等一下。
    private func settled(_ limit: TimeInterval, steady: Int = 1, _ wanted: (String) -> Bool) async -> Bool {
        let deadline = now + limit
        var last: String?, repeats = 0
        while true {
            let got = behind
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
