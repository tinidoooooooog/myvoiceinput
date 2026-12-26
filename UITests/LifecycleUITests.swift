import XCTest

/// 在模擬器上實際操作：真的 App、麥克風、背景切換和鍵盤擴充，只有辨識伺服器是假的（scripts/mock-server.py）。
final class LifecycleUITests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.chechangche.voiceinput")
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let notice = "已自動結束，內容在歷史紀錄"

    override func setUp() { continueAfterFailure = false }

    private func received() -> Int {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8765/received")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let done = expectation(description: "received")
        var total = -1
        URLSession.shared.dataTask(with: request) { data, _, _ in
            total = data.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? -1
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return total
    }

    private func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    private func picture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func launch(_ screen: String = "app-lifecycle") {
        app.launchArguments = ["-uiPreview", screen, "-AppleLanguages", "(zh-Hant-TW)", "-AppleLocale", "zh_TW"]
        app.launch()
    }

    private func startInApp(_ screen: String = "app-lifecycle") {
        launch(screen)
        app.buttons["開始說話"].tap()
        XCTAssertTrue(app.buttons["結束錄音"].waitForExistence(timeout: 5))
        pause(1.5)
        assertSending("開始後有送出聲音")
    }

    private func assertSending(_ message: String) {
        let before = received()
        pause(1)
        XCTAssertGreaterThan(received(), before, message)
    }

    /// 離開後最多幾秒，聲音不再增加；回到 App 有提示、待命還開著、內容在歷史
    private func assertStopped(_ name: String, returns: Bool = true) {
        let start = Date()
        var last = received(), changed = start
        while -changed.timeIntervalSinceNow < 2, -start.timeIntervalSinceNow < 10 {
            pause(0.1)
            let now = received()
            if now != last { last = now; changed = Date() }
        }
        print("LIFECYCLE \(name): 最後一包聲音在離開後 \(String(format: "%.1f", changed.timeIntervalSince(start))) 秒")
        XCTAssertLessThan(changed.timeIntervalSince(start), 1.5, "\(name)：停得太慢")
        if returns { app.activate() }
        XCTAssertTrue(app.staticTexts[notice].waitForExistence(timeout: 5), "\(name)：沒有提示")
        picture(name)
        app.tabBars.buttons["說話"].tap()
        XCTAssertEqual(app.switches["鍵盤待命"].firstMatch.value as? String, "1", "\(name)：待命被關掉")
        app.tabBars.buttons["歷史"].tap()
        XCTAssertTrue(app.staticTexts["明天下午三點開會記得帶電腦"].waitForExistence(timeout: 3), "\(name)：歷史沒有內容")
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
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        pause(3)
        let locked = received()
        pause(2)
        XCTAssertEqual(received(), locked, "鎖定螢幕：聲音還在送")
        XCUIDevice.shared.press(.home)
        pause(1)
        springboard.swipeUp()
        assertStopped("鎖定螢幕")
    }

    func testTab() {
        startInApp()
        app.tabBars.buttons["設定"].tap()
        assertStopped("切換分頁", returns: false)
    }

    func testControlCenter() {
        startInApp()
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.005))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.6)))
        pause(3)
        picture("控制中心")
        assertSending("拉下控制中心時應該繼續錄")
        XCUIDevice.shared.press(.home)
        pause(1)
        app.activate()
        XCTAssertTrue(app.buttons["結束錄音"].waitForExistence(timeout: 3), "控制中心：被誤停")
    }

    func testNotificationCenter() {
        startInApp()
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.005))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.8)))
        pause(3)
        picture("通知中心")
        let before = received()
        pause(1.5)
        print("LIFECYCLE 通知中心: \(received() > before ? "繼續錄" : "停了")，App 狀態 \(app.state.rawValue)")
    }

    func testSystemAlert() {
        startInApp("app-lifecycle-alert")
        XCTAssertTrue(springboard.alerts.firstMatch.waitForExistence(timeout: 12), "系統提示沒出現")
        picture("系統提示")
        pause(1)
        assertSending("系統提示出現時應該繼續錄")
        springboard.alerts.buttons.element(boundBy: 1).tap()
        XCTAssertTrue(app.buttons["結束錄音"].waitForExistence(timeout: 3), "系統提示：被誤停")
    }
}

/// 真的鍵盤擴充，裝在別的 App 的輸入框裡。
final class RealKeyboardUITests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.chechangche.voiceinput")
    private let host = XCUIApplication(bundleIdentifier: "com.chechangche.voiceinput.harness")
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")

    override func setUp() { continueAfterFailure = false }

    func testExplore() {
        settings.launch()
        for name in ["General", "Keyboard", "Keyboards", "Add New Keyboard..."] {
            let row = settings.staticTexts[name].firstMatch
            for _ in 0..<6 where !(row.exists && row.isHittable) { settings.swipeUp() }
            print("KEYBOARD row \(name) \(row.exists)")
            guard row.exists else { print(settings.debugDescription); return XCTFail(name) }
            row.tap()
            Thread.sleep(forTimeInterval: 1.5)
        }
        print(settings.debugDescription)
        settings.staticTexts.matching(NSPredicate(format: "label CONTAINS '免拍字'")).firstMatch.tap()
        Thread.sleep(forTimeInterval: 1.5)
        settings.staticTexts.matching(NSPredicate(format: "label CONTAINS '免拍字'")).firstMatch.tap()
        Thread.sleep(forTimeInterval: 1.5)
        settings.switches.firstMatch.tap()
        Thread.sleep(forTimeInterval: 1.5)
        print(settings.debugDescription)
        let allow = settings.alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }

        app.launchArguments = ["-uiPreview", "app-lifecycle"]
        app.launch()
        app.switches["鍵盤待命"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        host.launchArguments = ["-host"]
        host.launch()
        host.textFields["A"].tap()
        Thread.sleep(forTimeInterval: 2)
        print(host.debugDescription)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }
}
