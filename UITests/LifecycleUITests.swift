import XCTest

/// 在模擬器上實際操作：真的 App、麥克風、背景切換和鍵盤擴充，只有辨識伺服器是假的（scripts/mock-server.py）。
final class LifecycleUITests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.chechangche.voiceinput")
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let notice = "已自動結束，內容在歷史紀錄"

    override func setUp() { continueAfterFailure = false }

    private func launch(_ screen: String = "app-lifecycle") {
        app.launchArguments = ["-uiPreview", screen, "-AppleLanguages", "(zh-Hant-TW)", "-AppleLocale", "zh_TW"]
        app.launch()
    }

    private func startInApp(_ screen: String = "app-lifecycle") {
        launch(screen)
        app.buttons["開始說話"].tap()
        XCTAssertTrue(app.buttons["結束說話"].waitForExistence(timeout: 5))
        pause(1.5)
        assertSending("開始後有送出聲音")
    }

    private func assertSending(_ message: String) { XCTAssertTrue(isSending(), message) }

    /// 離開後最多幾秒，聲音不再增加；回到 App 有提示、待命還開著、內容在歷史
    private func assertStopped(_ name: String, returns: Bool = true) {
        let seconds = secondsUntilQuiet(), last = received()
        print("LIFECYCLE \(name): 最後一包聲音在離開後 \(String(format: "%.1f", seconds)) 秒")
        // 進背景的通知要等離開動畫跑完才來，CI 的模擬器又比手機慢
        XCTAssertLessThan(seconds, 3, "\(name)：停得太慢")
        if returns { app.activate() }
        XCTAssertTrue(app.staticTexts[notice].waitForExistence(timeout: 5), "\(name)：沒有提示")
        picture(name)
        app.tabBars.buttons["說話"].tap()
        XCTAssertEqual(app.switches["鍵盤待命"].firstMatch.value as? String, "1", "\(name)：待命被關掉")
        app.tabBars.buttons["歷史"].tap()
        XCTAssertTrue(app.staticTexts["週五傍晚六點去接小孩再買牛奶"].waitForExistence(timeout: 3), "\(name)：歷史沒有內容")
        XCTAssertEqual(received(), last, "\(name)：之後又送了聲音")
    }

    func testHome() {
        startInApp()
        XCUIDevice.shared.press(.home)
        assertStopped("回主畫面")
    }

    func testOtherApp() {
        startInApp()
        XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").activate()
        assertStopped("換到別的 App")
    }

    func testLock() {
        startInApp()
        lock()
        let seconds = secondsUntilQuiet()
        print("LIFECYCLE 鎖定後 \(String(format: "%.1f", seconds)) 秒不再送")
        XCTAssertLessThan(seconds, 3)
        unlock()
        assertStopped("鎖定螢幕")
    }

    func testTab() {
        startInApp()
        app.tabBars.buttons["設定"].tap()
        assertStopped("切換分頁", returns: false)
    }

    func testControlCenter() {
        startInApp()
        openControlCenter()
        picture("控制中心")
        assertSending("拉下控制中心時應該繼續錄")
        XCUIDevice.shared.press(.home)
        pause(1)
        app.activate()
        XCTAssertTrue(app.buttons["結束說話"].waitForExistence(timeout: 3), "控制中心：被誤停")
    }

    func testNotificationCenter() {
        startInApp()
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.005))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.8)))
        pause(3)
        picture("通知中心")
        assertSending("拉下通知中心時應該繼續錄")
        XCUIDevice.shared.press(.home)
        pause(1)
        app.activate()
        XCTAssertTrue(app.buttons["結束說話"].waitForExistence(timeout: 3), "通知中心：被誤停")
    }

    func testSystemAlert() {
        startInApp("app-lifecycle-alert")
        XCTAssertTrue(springboard.alerts.firstMatch.waitForExistence(timeout: 30), "系統提示沒出現")
        picture("系統提示")
        pause(1)
        assertSending("系統提示出現時應該繼續錄")
        springboard.alerts.buttons.element(boundBy: 1).tap()
        XCTAssertTrue(app.buttons["結束說話"].waitForExistence(timeout: 3), "系統提示：被誤停")
    }
}

/// 真的鍵盤擴充，裝在別的 App（KeyboardHarness -host）的輸入框裡。
final class RealKeyboardUITests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.chechangche.voiceinput")
    private let host = XCUIApplication(bundleIdentifier: "com.chechangche.voiceinput.harness")
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    private let head = "週五傍晚六點"

    private var fieldA: XCUIElement { host.textFields["A"] }
    private var fieldB: XCUIElement { host.textFields["B"] }

    private func tapRow(_ text: String) {
        let match = NSPredicate(format: "label CONTAINS %@ OR identifier == %@", text, text)
        // 各頁有的是 UIKit 的表格，有的是 SwiftUI 的按鈕
        for _ in 0..<6 {
            for kind in [settings.cells, settings.buttons, settings.staticTexts] {
                let row = kind.matching(match).firstMatch
                if row.exists, row.isHittable {
                    row.tap()
                    pause(1.5)
                    return
                }
            }
            settings.swipeUp()
        }
        print(settings.debugDescription)
        XCTFail("設定裡找不到 \(text)")
    }

    private func enableKeyboard() {
        settings.launch()
        ["General", "Keyboard", "KEYBOARDS"].forEach(tapRow)
        // 前一個測試加過了
        if settings.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "免拍字")).firstMatch.exists { return }
        ["Add New Keyboard", "免拍字"].forEach(tapRow)
        picture("加入鍵盤")
        tapRow("免拍字")
        let access = settings.switches.firstMatch
        if !access.exists { print(settings.debugDescription) }
        access.switches.firstMatch.exists ? access.switches.firstMatch.tap() : access.tap()
        let allow = settings.alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 5) { allow.tap() }
        pause(1)
        picture("完整取用")
    }

    private func showKeyboard() {
        if !host.buttons["開始說話"].exists { fieldA.tap(); pause(2) }
        for _ in 0..<4 where !host.buttons["開始說話"].exists {
            let globe = host.buttons["Next keyboard"].exists ? host.buttons["Next keyboard"] : host.buttons["下一個鍵盤"]
            guard globe.exists else { break }
            globe.tap()
            pause(1.5)
        }
    }

    private func value(_ field: XCUIElement) -> String { field.value as? String ?? "" }

    /// 在 A 用真的鍵盤開始說話。回傳開始後 A 裡的字。
    private func talk() -> String {
        showKeyboard()
        if !host.buttons["開始說話"].exists { print(host.debugDescription); picture("沒有鍵盤") }
        XCTAssertTrue(host.buttons["開始說話"].exists, "鍵盤沒有出現")
        host.buttons["開始說話"].tap()
        for _ in 0..<50 where !value(fieldA).hasSuffix(head) { pause(0.2) }
        let sending = isSending()
        print("KEYBOARD 開始：A=\(value(fieldA))，送出聲音 \(sending)")
        XCTAssertTrue(sending)
        return value(fieldA)
    }

    private func checkStopped(_ name: String, field expected: String, then back: () -> Void = {}) {
        let seconds = secondsUntilQuiet()
        back()
        host.activate()
        pause(1)
        let ok = seconds < 5 && value(fieldA) == expected && value(fieldB) == "B"
        print("KEYBOARD \(ok ? "ok" : "FAIL") \(name)：\(String(format: "%.1f", seconds)) 秒後不再送，A=\(value(fieldA))，B=\(value(fieldB))")
        picture(name)
        XCTAssertTrue(ok, name)
    }

    func testRealKeyboard() {
        continueAfterFailure = false
        enableKeyboard()
        app.launchArguments = ["-uiPreview", "app-lifecycle"]
        app.launch()
        app.switches["鍵盤待命"].switches.firstMatch.tap()
        pause(1)
        XCTAssertEqual(app.switches["鍵盤待命"].firstMatch.value as? String, "1")
        host.launchArguments = ["-host"]
        host.launch()
        continueAfterFailure = true

        var text = talk()
        fieldB.tap()
        checkStopped("換輸入框", field: text)

        fieldA.tap()
        text = talk()
        openControlCenter()
        let sending = isSending()
        print("KEYBOARD \(sending ? "ok" : "FAIL") 控制中心：繼續錄 \(sending)")
        XCTAssertTrue(sending, "控制中心：被誤停")
        XCUIDevice.shared.press(.home)
        pause(1)
        host.activate()
        host.buttons["換對話"].tap()
        checkStopped("換對話", field: "別的對話")

        text = talk()
        XCUIDevice.shared.press(.home)
        checkStopped("回主畫面", field: text)

        text = talk()
        lock()
        checkStopped("鎖定螢幕", field: text) { unlock() }

        text = talk()
        host.buttons["收鍵盤"].tap()
        checkStopped("收鍵盤", field: text)

        text = talk()
        print("KEYBOARD 關掉鍵盤行程：\(server("kill-keyboard"))")
        checkStopped("鍵盤被系統關掉", field: text)

        app.activate()
        app.tabBars.buttons["歷史"].tap()
        pause(1)
        picture("歷史")
        print("KEYBOARD 歷史 \(app.staticTexts.matching(identifier: "週五傍晚六點去接小孩再買牛奶").count) 筆")
        directRecording()
    }

    private func key(_ label: String) -> XCUIElement {
        host.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }
    private var article: XCUIElement { host.textViews["C"] }
    private var place: String { host.staticTexts["place"].label }

    private func check(_ name: String, _ ok: Bool) {
        print("KEYBOARD \(ok ? "ok" : "FAIL") \(name)：\(place)，C=\(String(value(article).suffix(24)))")
        if !ok { picture(name) }
        XCTAssertTrue(ok, name)
    }

    /// 真的鍵盤擴充裡，刪除和復原對別的 App 有沒有效。
    func testEditing() {
        continueAfterFailure = false
        enableKeyboard()
        host.launchArguments = ["-host"]
        host.launch()
        showKeyboard()
        continueAfterFailure = true
        host.buttons["短句"].tap()
        pause(2)
        picture("編輯-待命")

        key("刪除").tap()
        pause(1)
        check("點一下刪一字", value(article) == "早安今天")
        key("復原").tap()
        pause(1)
        check("刪字復原", value(article) == "早安今天好")
        for (times, left) in [(2, "早安今"), (3, "早安"), (5, "")] {
            key("刪除").tap(withNumberOfTaps: times, numberOfTouches: 1)
            pause(1.5)
            check("快點 \(times) 下刪 \(times) 個字", value(article) == left)
            key("復原").tap()
            pause(1)
            check("快點 \(times) 下復原", value(article) == "早安今天好")
        }
        key("逗號").tap()
        pause(0.6)
        key("句號").tap()
        pause(1)
        check("標點替換", value(article) == "早安今天好。")
        key("換行").tap()
        pause(1)
        key("復原").tap()
        pause(1)
        check("換行復原", value(article) == "早安今天好。")
        key("刪除").press(forDuration: 2)
        pause(2)
        check("按住清空短訊息", value(article) == "")
        picture("編輯-清空")
        key("復原").tap()
        pause(1)
        check("短訊息復原", value(article) == "早安今天好。")

        host.buttons["長文章"].tap()
        pause(2)
        key("刪除").press(forDuration: 2)
        // 只比字數：放開時游標可能正往前看一格、還沒回來，字不會再少
        let count = { self.place.components(separatedBy: "／").last ?? "" }
        let released = count()
        pause(1.5)
        check("按住 2 秒放開（\(released)），馬上停", count() == released && !released.contains("和原本一樣"))
        key("復原").tap()
        pause(2)
        check("按到一半的，一次復原", place.contains("和原本一樣") && place.contains("游標 500／"))

        // 前面 500 個字全部刪完；後面不動
        key("刪除").press(forDuration: 25)
        pause(3)
        check("按住刪完游標前面，後面不動", place.contains("游標 0／667 字"))
        key("復原").tap()
        pause(2)
        check("長文章復原，一字不差、游標回到原處", place.contains("和原本一樣") && place.contains("游標 500／"))

        key("逗號").tap()
        pause(1)
        fieldA.tap()
        pause(2)
        check("換輸入框後復原鍵是灰的", !key("復原").isEnabled && value(fieldA) == "A")

        XCUIDevice.shared.orientation = .landscapeLeft
        pause(2)
        picture("編輯-橫向")
        XCUIDevice.shared.orientation = .portrait
        pause(1)
        print("KEYBOARD 記憶體，編輯後：\(server("memory"))")
    }

    /// 重新打開鍵盤，而且 A 只剩短短一句，點下去游標一定在最後
    private func startOver() {
        host.buttons["收鍵盤"].tap()
        host.buttons["換對話"].tap()
        fieldA.tap()
        pause(1)
    }

    /// 鍵盤直接錄音：待命關掉、主 App 也關掉，只剩鍵盤自己。
    private func directRecording() {
        app.launch()   // 會清掉上面那幾筆歷史
        if app.switches["鍵盤待命"].firstMatch.value as? String == "1" { app.switches["鍵盤待命"].switches.firstMatch.tap() }
        pause(1)
        picture("直接錄音-待命關閉")
        app.terminate()
        host.activate()
        startOver()
        pause(2)
        picture("直接錄音-還沒按")
        print("KEYBOARD 記憶體，還沒按：\(server("memory"))")

        var text = talk()
        picture("直接錄音-錄音中")
        print("KEYBOARD 記憶體，錄音中：\(server("memory"))")
        host.buttons["結束說話"].tap()
        pause(3)
        checkStopped("直接錄音-按結束", field: text + "去接小孩再買牛奶")

        // 聆聽中改字：假伺服器每條連線都從頭講同一句
        startOver()
        text = talk()
        key("刪除").tap()
        pause(3)
        let cut = value(fieldA), rest = "去接小孩再買牛奶"
        check("聆聽中刪一個字，之後講的接上（\(cut)）", cut == String(text.dropLast()) + head)
        key("逗號").tap()
        pause(4)
        let marked = value(fieldA)
        check("聆聽中加逗號，晚到的字在前面（\(marked)）", marked == cut + rest + "，" + head)
        XCTAssertTrue(isSending(), "聆聽中改字：錄音斷了")
        picture("直接錄音-聆聽中改字")
        host.buttons["結束說話"].tap()
        pause(4)
        check("改過字的定稿（\(value(fieldA))）", value(fieldA) == marked + rest)
        key("復原").tap()
        pause(1)
        check("改過字的，一次復原（\(value(fieldA))）", value(fieldA) == "別的對話")

        startOver()
        text = talk()
        openControlCenter()
        let sending = isSending()
        print("KEYBOARD \(sending ? "ok" : "FAIL") 直接錄音-控制中心：繼續錄 \(sending)")
        picture("直接錄音-控制中心")
        XCUIDevice.shared.press(.home)
        pause(1)
        host.activate()
        text = value(fieldA)
        fieldB.tap()
        checkStopped("直接錄音-換輸入框", field: text)
        pause(3)

        fieldA.tap()
        text = talk()
        host.buttons["換對話"].tap()
        checkStopped("直接錄音-換對話", field: "別的對話")
        pause(3)

        text = talk()
        XCUIDevice.shared.press(.home)
        checkStopped("直接錄音-回主畫面", field: text)

        text = talk()
        lock()
        checkStopped("直接錄音-鎖定螢幕", field: text) { unlock() }

        text = talk()
        host.buttons["收鍵盤"].tap()
        checkStopped("直接錄音-收鍵盤", field: text)

        text = talk()
        print("KEYBOARD 關掉鍵盤行程：\(server("kill-keyboard"))")
        checkStopped("直接錄音-鍵盤被系統關掉", field: text)

        app.launchArguments = []   // 不用測試畫面，才不會清掉歷史
        app.launch()
        app.tabBars.buttons["歷史"].tap()
        pause(1)
        picture("直接錄音-歷史")
        let rows = app.staticTexts.allElementsBoundByIndex.map(\.label).filter { $0.hasPrefix(head) }
        print("KEYBOARD 直接錄音歷史：\(rows)")
        XCTAssertEqual(rows.count, 7, "每一句都要在歷史裡，而且只有一筆")
        app.tabBars.buttons["設定"].tap()
        for _ in 0..<3 where !app.buttons["鍵盤錄音紀錄"].isHittable { app.swipeUp() }
        app.buttons["鍵盤錄音紀錄"].tap()
        pause(1)
        picture("直接錄音-紀錄")
        for row in app.cells.allElementsBoundByIndex.map(\.label) + app.staticTexts.allElementsBoundByIndex.map(\.label) where row.contains("MB") {
            print("KEYBOARD 紀錄：\(row)")
        }
    }
}

extension XCTestCase {
    func received() -> Int { Int(server("received")) ?? -1 }

    @discardableResult
    func server(_ path: String) -> String {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8765/\(path)")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let done = expectation(description: "received")
        var text = ""
        URLSession.shared.dataTask(with: request) { data, _, _ in
            text = String(decoding: data ?? Data(), as: UTF8.self)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 40)
        return text
    }

    func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func picture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// 聲音最後一次增加是在幾秒後；連續 2 秒沒增加才算停，10 秒還沒停就回傳 10
    func secondsUntilQuiet() -> TimeInterval {
        let start = Date()
        var last = received(), changed = start
        while -changed.timeIntervalSinceNow < 2 {
            if -start.timeIntervalSinceNow > 10 { return 10 }
            pause(0.1)
            let now = received()
            if now != last { last = now; changed = Date() }
        }
        return changed.timeIntervalSince(start)
    }

    func isSending() -> Bool {
        let before = received()
        pause(1)
        return received() > before
    }

    func openControlCenter() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.005))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.6)))
        pause(3)
    }

    func lock() { XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton")) }

    func unlock() {
        XCUIDevice.shared.press(.home)
        pause(1)
        XCUIApplication(bundleIdentifier: "com.apple.springboard").swipeUp()
        pause(1)
    }
}
