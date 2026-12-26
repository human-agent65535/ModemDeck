import XCTest
import UIKit

/// Run only against scripts/uat-mock-server.mjs --mutable on loopback. All
/// identities and operations below are disposable synthetic fixture data.
@MainActor
final class CommunicationUXTests: XCTestCase {
    private let server = "https://127.0.0.1:18943"
    private let token = "md_ios_" + String(repeating: "A", count: 43)
    private let threadID = "uat-line-a:+12025550101"

    private func fixture(_ path: String, body: [String: Any]? = nil, method: String = "POST") async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: server + path)!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = method
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private func launch(configuration: [String: Any] = [:], callSurface: Bool = false, testAudio: Bool = false, waitForActivity: Bool = true, environment: [String: String] = [:], arguments: [String] = []) async throws -> XCUIApplication {
        continueAfterFailure = false
        _ = try await fixture("/__uat/reset", body: [:])
        if !configuration.isEmpty {
            _ = try await fixture("/__uat/configure", body: configuration)
        }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment = [
            "MODEMDECK_UAT_MODE": "1", "MODEMDECK_UAT_SERVER_URL": server,
            "MODEMDECK_UAT_TOKEN": token, "MODEMDECK_UAT_INITIAL_SECTION": "home"
        ]
        app.launchEnvironment.merge(environment) { _, next in next }
        app.launchArguments = arguments
        if callSurface {
            app.launchEnvironment["MODEMDECK_UAT_CALL_STATE"] = environment["MODEMDECK_UAT_CALL_STATE"] ?? "active"
            app.launchEnvironment["MODEMDECK_UAT_TEST_AUDIO_DYNAMIC"] = "1"
        }
        if testAudio { app.launchEnvironment["MODEMDECK_UAT_TEST_AUDIO"] = "1" }
        app.launch()
        if !callSurface && waitForActivity {
            XCTAssertTrue(app.buttons["activity-message-\(threadID)"].waitForExistence(timeout: 20))
            allowNotifications()
        }
        return app
    }

    private static var answeredNotifications = false
    /// A paired app is asked about notifications once per installation, so on a new simulator the first test finds the question.
    private func allowNotifications() {
        guard !Self.answeredNotifications else { return }
        Self.answeredNotifications = true
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons
            .matching(NSPredicate(format: "label IN %@", ["允许", "Allow"])).firstMatch
        if allow.waitForExistence(timeout: 5) { allow.tap() }
    }

    func testSlowHistorySyncDoesNotDisableControls() async throws {
        let app = try await launch(configuration: ["historyDelayMS": 30000], waitForActivity: false)
        XCTAssertTrue(section(app, "messages").waitForExistence(timeout: 5))
        section(app, "messages").tap()
        let compose = app.buttons["新建短信"]
        XCTAssertTrue(compose.waitForExistence(timeout: 5))
        let ready = NSPredicate { _, _ in compose.isEnabled }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: ready, object: compose)], timeout: 5)
        let state = try await fixture("/__uat/state")
        XCTAssertGreaterThan(state["historyReadsStarted"] as? Int ?? 0, 0)
        XCTAssertEqual(state["historyReadsCompleted"] as? Int, 0, "Controls must be usable before slow history completes")
        compose.tap()
        XCTAssertTrue(app.textFields["姓名或号码"].waitForExistence(timeout: 3))
        capture("startup-during-history-sync", app: app)
    }

    func testLargeCachedHistoryKeepsLaunchAndTabsResponsive() async throws {
        // Until Settings opens after a relaunch, the test runner's own waiting included.
        func reopen(_ app: XCUIApplication) -> TimeInterval {
            app.terminate()
            let started = Date()
            app.launch()
            XCTAssertTrue(section(app, "settings").waitForExistence(timeout: 5))
            section(app, "settings").tap()
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "偏好设置")).firstMatch.waitForExistence(timeout: 3))
            return Date().timeIntervalSince(started)
        }
        let short = reopen(try await launch())
        let app = try await launch(configuration: ["largeHistory": true])
        let loaded = NSPredicate { _, _ in app.buttons["recent-calls-all"].label.contains("3,003") || app.buttons["recent-calls-all"].label.contains("3003") }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: loaded, object: app)], timeout: 20)
        // Relaunch with thousands of cached rows across 900 days, then exercise
        // both fresh-cache rendering and a tab switch rather than timing a splash.
        let long = reopen(app)
        XCTAssertLessThan(long, short * 2, "Cached history must not monopolize the UI thread at launch")
        section(app, "home").tap()
        XCTAssertTrue(app.buttons["activity-message-\(threadID)"].waitForExistence(timeout: 5))
        capture("startup-large-cached-history", app: app)
    }

    func testSwitchingTabsClosesLeadingAndTrailingSwipeActions() async throws {
        let app = try await launch()
        let names = ["home", "messages", "calls", "contacts"]
        // iPadOS lays a page out higher once it has been left for the first time.
        if UIDevice.current.userInterfaceIdiom == .pad { for name in names { section(app, name).tap() } }
        for name in names {
            let other = name == "home" ? "messages" : "home"
            section(app, name).tap()
            let id = ["home": "activity-message-\(threadID)", "messages": "message-\(threadID)",
                      "calls": "call-uat-call-missed", "contacts": "contact-uat-contact-example"][name]!
            let row = app.buttons[id]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            let restingY = row.frame.minY
            row.swipeLeft()
            XCTAssertTrue(app.buttons["删除"].waitForExistence(timeout: 3))
            section(app, other).tap()
            section(app, name).tap()
            XCTAssertFalse(app.buttons["删除"].exists, "\(name) retained its trailing swipe")
            XCTAssertEqual(row.frame.minY, restingY, accuracy: 2, "Switching tabs must retain the list position")
            if name != "contacts" {
                let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
                let end = row.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: end)
                XCTAssertTrue(app.buttons["标为已读"].waitForExistence(timeout: 3))
                section(app, other).tap()
                section(app, name).tap()
                XCTAssertFalse(app.buttons["标为已读"].exists, "\(name) retained its leading swipe")
            }
        }
    }

    /// A section in the system tab bar (iPhone) or sidebar (iPad), found by its title. Settings is
    /// a sheet opened from each page's leading button; leaving it for a section closes it first.
    private func section(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        if id == "settings" { return app.buttons["open-settings"].firstMatch }
        let done = app.buttons["settings-done"]
        if done.exists { done.tap() }
        let title = ["home": "最近", "messages": "短信", "contacts": "联系人", "calls": "通话"][id]!
        let tab = app.tabBars.buttons[title]
        if tab.exists { return tab }
        // Badges extend the label ("短信, 1"), in the sidebar and in the floating tab bar.
        let labelled = NSPredicate(format: "label == %@ OR label BEGINSWITH %@", title, title + ",")
        let sidebarItem = app.collectionViews.cells.matching(labelled).firstMatch
        if sidebarItem.exists { return sidebarItem }
        return app.buttons.matching(labelled).firstMatch
    }

    /// A page's own button with this label, not the tab bar item of the same name.
    private func contentButton(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.scrollViews.buttons[label].firstMatch
    }

    /// The system's back button, or the one with which Recordings returns to Calls side by side.
    private func backButton(_ app: XCUIApplication) -> XCUIElement {
        app.navigationBars.buttons.matching(NSPredicate(format: "identifier IN %@", ["BackButton", "recordings-close"])).firstMatch
    }

    private func capture(_ name: String, app: XCUIApplication) {
        // Full-screen capture preserves the iPad compositor's orientation and
        // window bounds; app-region snapshots can crop after device rotation.
        let screenshot = UIDevice.current.userInterfaceIdiom == .pad
            ? XCUIScreen.main.screenshot() : app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testDeviceDiagnosticsConsentPersistsAndUploads() async throws {
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        _ = try await fixture("/__uat/reset", body: [:])
        let app = XCUIApplication()
        app.launchEnvironment = ["MODEMDECK_UAT_MODE": "1", "MODEMDECK_UAT_SERVER_URL": server,
            "MODEMDECK_UAT_TOKEN": token, "MODEMDECK_UAT_INITIAL_SECTION": "home",
            "MODEMDECK_UAT_DIAGNOSTICS_RESET": "1"]
        app.launch()
        func openDiagnostics() {
            XCTAssertTrue(section(app, "settings").waitForExistence(timeout: 15))
            section(app, "settings").tap()
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "手机诊断")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
            XCTAssertTrue(app.switches["diagnostics-upload-toggle"].waitForExistence(timeout: 5))
        }
        openDiagnostics()
        let toggle = app.switches["diagnostics-upload-toggle"]
        XCTAssertEqual(toggle.value as? String, "0")
        let before = try await fixture("/__uat/state")
        XCTAssertTrue((before["diagnosticBatches"] as? [Any] ?? []).isEmpty)
        capture("device-diagnostics-off", app: app)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        app.launchEnvironment.removeValue(forKey: "MODEMDECK_UAT_DIAGNOSTICS_RESET")
        app.terminate()
        app.launch()
        openDiagnostics()
        XCTAssertEqual(toggle.value as? String, "1", "Consent must survive relaunch")
        var batches: [[String: Any]] = []
        for _ in 0..<30 {
            batches = (try await fixture("/__uat/state"))["diagnosticBatches"] as? [[String: Any]] ?? []
            if batches.flatMap({ $0["events"] as? [[String: Any]] ?? [] }).contains(where: { $0["category"] as? String == "api" }) { break }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        let events = batches.flatMap { $0["events"] as? [[String: Any]] ?? [] }
        XCTAssertTrue(events.contains { $0["category"] as? String == "app" })
        XCTAssertTrue(events.contains { $0["category"] as? String == "api" }, "Actual URLSession results must reach the collector")
        let uploaded = String(data: try JSONSerialization.data(withJSONObject: batches), encoding: .utf8)!
        for secret in [token, "+12025550101", "示例联系人", "第三条未读 UAT 消息"] {
            XCTAssertFalse(uploaded.contains(secret), "Diagnostic upload leaked communication data")
        }
        capture("device-diagnostics-on", app: app)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "0")
        try await Task.sleep(nanoseconds: 500_000_000)
        let countAfterOff = ((try await fixture("/__uat/state"))["diagnosticBatches"] as? [Any] ?? []).count
        app.terminate()
        app.launch()
        openDiagnostics()
        XCTAssertEqual(toggle.value as? String, "0")
        try await Task.sleep(nanoseconds: 2_500_000_000)
        let after = try await fixture("/__uat/state")
        XCTAssertEqual((after["diagnosticBatches"] as? [Any] ?? []).count, countAfterOff,
                       "Disabled diagnostics must not upload new foreground/API events")
    }

    func testCompactCollectionHeadersKeepSearchAndFiltersUsable() async throws {
        let app = try await launch()
        func appearance(_ value: String) {
            section(app, "settings").tap()
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "偏好设置")).firstMatch.tap()
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "显示模式")).firstMatch.tap()
            app.buttons[value].tap()
            backButton(app).tap()
        }
        appearance("浅色")
        section(app, "messages").tap()
        let row = app.buttons["message-\(threadID)"]
        let service = app.buttons["message-uat-line-a:UAT-SERVICE"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let searchButton = app.searchFields.firstMatch
        let filters = app.buttons["collection-filters"]
        XCTAssertLessThanOrEqual(row.frame.minY - searchButton.frame.minY, 110)
        XCTAssertTrue(searchButton.exists, "The system search field sits under the large title")
        capture("compact-messages-light", app: app)
        app.buttons["未读"].tap()
        filters.tap()
        app.buttons["仅收藏"].tap()
        XCTAssertTrue((filters.value as? String)?.contains("1") == true)
        filters.tap()
        if !app.buttons["Line A"].exists { app.buttons["线路"].tap() }
        app.buttons["Line A"].tap()
        XCTAssertTrue((filters.value as? String)?.contains("2") == true)
        searchButton.tap()
        let query = app.searchFields.firstMatch
        XCTAssertTrue(query.waitForExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Search should focus in one tap")
        query.typeText("示例")
        XCTAssertTrue(row.exists)
        XCTAssertFalse(service.exists)
        capture("compact-messages-search", app: app)
        section(app, "contacts").tap()
        let contact = app.buttons["contact-uat-contact-example"]
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(contact.frame.minY - app.navigationBars.firstMatch.frame.maxY, 62)
        XCTAssertTrue(app.buttons["新建联系人"].isHittable)
        capture("compact-contacts-light", app: app)
        section(app, "messages").tap()
        XCTAssertEqual(query.value as? String, "示例")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Returning to the tab must not reopen the keyboard")
        closeSearch(app)
        XCTAssertTrue(app.buttons["未读"].isSelected)
        XCTAssertTrue((filters.value as? String)?.contains("2") == true)
        filters.tap()
        app.buttons["清除筛选"].tap()
        XCTAssertFalse(filters.isSelected)
        app.buttons["全部"].tap()
        XCTAssertTrue(service.waitForExistence(timeout: 3))
        section(app, "calls").tap()
        let call = app.buttons["call-uat-call-example"]
        XCTAssertTrue(call.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(call.frame.minY - app.navigationBars.firstMatch.frame.maxY, 110)
        app.buttons["有录音"].tap()
        XCTAssertTrue(call.exists)
        XCTAssertFalse(app.buttons["call-uat-call-missed"].exists)
        capture("compact-calls-light", app: app)
        app.buttons["录音管理"].firstMatch.tap()
        XCTAssertTrue(app.buttons["recording-uat-recording-example"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.searchFields.firstMatch.exists, "Recordings keeps its own search")
        capture("compact-recordings-light", app: app)
        backButton(app).tap()
        appearance("深色")
        section(app, "messages").tap()
        capture("compact-messages-dark", app: app)
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(row.waitForExistence(timeout: 4))
            capture("compact-messages-ipad-landscape", app: app)
        }
    }

    /// The search field's own button, which follows the device language, clears it and ends the search.
    private func closeSearch(_ app: XCUIApplication) {
        app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "关闭", "Cancel", "Close", "清除文本", "Clear text"])).firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
    }

    /// Every list opens with its whole title and its search field, and looks the same again after a visit to another page
    /// or a search. Nobody has to pull it down first.
    func testEveryListShowsItsTitleAndSearchField() async throws {
        let app = try await launch(configuration: ["moreContacts": 30])
        defer { XCUIDevice.shared.orientation = .portrait }
        let titles = ["messages": "短信", "contacts": "联系人", "calls": "通话", "recordings": "录音管理"]
        func open(_ name: String) {
            if name == "recordings" { app.buttons["录音管理"].firstMatch.tap() } else { section(app, name).tap() }
        }
        for wide in UIDevice.current.userInterfaceIdiom == .pad ? [false, true] : [false] {
            if wide { await rotate(app, to: .landscapeLeft) }
            /// The title in large letters, the field below it.
            func assertWhole(_ name: String, _ when: String, line: UInt = #line) {
                let bar = app.navigationBars[titles[name]!], title = bar.staticTexts[titles[name]!], field = bar.searchFields.firstMatch
                XCTAssertTrue(field.waitForExistence(timeout: 5) && field.isHittable, "\(name) \(when): no search field", line: line)
                XCTAssertGreaterThan(title.frame.height, 30, "\(name) \(when): the title is folded away", line: line)
                XCTAssertGreaterThanOrEqual(field.frame.minY, title.frame.maxY, "\(name) \(when)", line: line)
            }
            for name in ["messages", "contacts", "calls", "recordings"] {
                open(name)
                assertWhole(name, "at first")
                capture("list-\(name)-\(wide ? "wide" : "tall")", app: app)
            }
            backButton(app).tap()
            for name in ["contacts", "messages", "calls"] {
                open(name)
                assertWhole(name, "after another page")
                let field = app.navigationBars[titles[name]!].searchFields.firstMatch
                field.tap()
                field.typeText("2")
                closeSearch(app)
                assertWhole(name, "after a search")
            }
        }
    }

    private func backgroundBrightness(app: XCUIApplication) -> Double {
        let screenshot = app.screenshot().image.cgImage!
        let area = CGRect(x: CGFloat(screenshot.width) * 0.015, y: CGFloat(screenshot.height) * 0.7, width: 4, height: 4)
        let sample = screenshot.cropping(to: area)!
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Double(Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])) / (3 * 255)
    }

    func testRefreshDesignFiltersAndDialerDraft() async throws {
        let app = try await launch()
        XCTAssertFalse(app.tabBars.buttons["录音管理"].exists, "Recordings is reached from Calls, not a tab")
        capture("refresh-recents-light", app: app)
        app.buttons["recent-calls-recorded"].tap()
        let recorded = app.buttons["call-uat-call-example"]
        let missed = app.buttons["call-uat-call-missed"]
        XCTAssertTrue(recorded.waitForExistence(timeout: 5))
        XCTAssertFalse(missed.exists)
        capture("refresh-calls-recorded", app: app)
        app.buttons["未接"].tap()
        XCTAssertTrue(missed.waitForExistence(timeout: 3))
        XCTAssertFalse(recorded.exists)
        app.buttons["全部"].tap()
        XCTAssertTrue(recorded.exists && missed.exists)
        // A quick horizontal swipe must expose row actions, not start selection.
        recorded.swipeLeft()
        XCTAssertTrue(app.buttons["删除"].waitForExistence(timeout: 3))
        recorded.swipeRight()
        recorded.press(forDuration: 0.65)
        XCTAssertTrue(app.staticTexts["已选择 1 项"].waitForExistence(timeout: 3))
        app.buttons["更多操作"].tap()
        XCTAssertTrue(app.buttons["复制号码"].waitForExistence(timeout: 3) && app.buttons["收藏"].exists)
        app.buttons["复制号码"].tap()
        capture("refresh-calls-selection", app: app)
        app.buttons["完成"].tap()
        app.buttons["录音管理"].firstMatch.tap()
        XCTAssertTrue(app.buttons["recording-uat-recording-example"].waitForExistence(timeout: 4))
        backButton(app).tap()
        app.buttons["拨号"].firstMatch.tap()
        XCTAssertTrue(app.buttons["dial-key-1"].waitForExistence(timeout: 3))
        for key in ["1", "2", "0", "2", "5", "5", "5", "0", "1", "0", "1"] { app.buttons["dial-key-" + key].tap() }
        let number = app.textFields["dial-number"]
        XCTAssertEqual(number.value as? String, "12025550101")
        capture("refresh-dialer-draft", app: app)
        app.buttons["dialer-collapse"].tap()
        // The keypad sits apart at the tab bar's end; its draft survives switching sections.
        section(app, "messages").tap()
        app.buttons["拨号"].firstMatch.tap()
        XCTAssertTrue(number.waitForExistence(timeout: 3))
        XCTAssertEqual(number.value as? String, "12025550101")
        app.buttons["dial-delete"].tap()
        XCTAssertEqual(number.value as? String, "1202555010")
        // Held down, it goes on until nothing is left, as in Phone.
        app.buttons["dial-delete"].press(forDuration: 4)
        XCTAssertEqual(number.value as? String, "输入号码")
        app.buttons["dialer-collapse"].tap()
        section(app, "settings").tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "偏好设置")).firstMatch.tap()
        XCUIDevice.shared.appearance = .light
        for (mode, dark) in [("深色", true), ("跟随系统", false), ("深色", true)] {
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "显示模式")).firstMatch.tap()
            app.buttons[mode].tap()
            try await Task.sleep(nanoseconds: 700_000_000)
            XCTAssertEqual(backgroundBrightness(app: app) < 0.3, dark, "Settings itself must show the chosen mode: \(mode)")
        }
        capture("refresh-settings-dark", app: app)
        backButton(app).tap()
        section(app, "messages").tap()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertLessThan(backgroundBrightness(app: app), 0.3, "The shell must actually adopt the selected dark appearance")
        capture("refresh-messages-dark", app: app)
        section(app, "contacts").tap()
        capture("refresh-contacts-dark", app: app)
        section(app, "calls").tap()
        capture("refresh-calls-dark", app: app)
        section(app, "home").tap()
        capture("refresh-recents-dark", app: app)
        app.buttons["拨号"].firstMatch.tap()
        XCTAssertTrue(app.buttons["dial-recording-status"].exists)
        capture("refresh-dialer-dark", app: app)
    }

    func testActiveCallCanCollapseAndRestoreWithoutLosingKeypad() async throws {
        let app = try await launch(callSurface: true)
        XCTAssertTrue(app.buttons["call-collapse"].waitForExistence(timeout: 12))
        app.buttons["拨号盘"].tap()
        try await Task.sleep(nanoseconds: 400_000_000)
        capture("refresh-active-call-keypad", app: app)
        app.buttons["call-collapse"].tap()
        XCTAssertTrue(app.buttons["call-restore"].waitForExistence(timeout: 4))
        section(app, "messages").tap()
        XCTAssertTrue(app.buttons["message-\(threadID)"].waitForExistence(timeout: 6))
        capture("refresh-mini-call", app: app)
        app.buttons["call-restore"].tap()
        XCTAssertTrue(app.buttons["隐藏拨号盘"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["call-collapse"].exists)
    }

    func testCallAudioControlsAndGuidanceRemainVisible() async throws {
        var app = try await launch(callSurface: true)
        XCTAssertTrue(app.buttons["call-speaker"].waitForExistence(timeout: 12))
        capture("call-audio-controls", app: app)
        app.buttons["call-collapse"].tap()
        XCTAssertTrue(app.buttons["call-restore"].waitForExistence(timeout: 4))
        app.buttons["call-restore"].tap()
        XCTAssertTrue(app.buttons["call-speaker"].waitForExistence(timeout: 4))
        app.terminate()
        app = try await launch(callSurface: true, testAudio: true)
        XCTAssertTrue(app.staticTexts["请说几句话 · 3s"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.progressIndicators["收音电平"].exists)
        XCTAssertTrue(app.buttons["call-speaker"].exists)
        XCTAssertTrue(app.buttons["挂断"].isHittable)
        capture("call-test-guidance-portrait", app: app)
        XCUIDevice.shared.orientation = .landscapeLeft
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(app.buttons["挂断"].isHittable)
        XCTAssertTrue(app.buttons["call-collapse"].isHittable)
        capture("call-test-guidance-landscape", app: app)
    }

    func testCallEndFeedbackAndExplicitTestResult() async throws {
        for test in [false, true] {
            let app = try await launch(callSurface: true, testAudio: test)
            let end = app.buttons["call-end"]
            XCTAssertTrue(end.waitForExistence(timeout: 8))
            end.tap()
            let result = app.staticTexts["call-ended-status"]
            // tap() already waits for app quiescence. A predicate wait polls at
            // one-second intervals and can miss the intentional one-second hold.
            XCTAssertTrue(result.exists, "Ending must provide feedback before the active surface disappears")
            capture(test ? "call-test-ended-result" : "call-ended-confirmed-feedback", app: app)
            XCTAssertFalse(app.buttons["call-mute"].exists)
            if test {
                let duration = app.staticTexts["call-ended-duration"].label
                try await Task.sleep(nanoseconds: 1_400_000_000)
                XCTAssertTrue(result.exists, "Test result requires explicit completion")
                XCTAssertEqual(app.staticTexts["call-ended-duration"].label, duration, "Ended duration must remain frozen")
                app.buttons["call-ended-done"].tap()
            }
            let gone = NSPredicate { _, _ in !result.exists }
            await fulfillment(of: [XCTNSPredicateExpectation(predicate: gone, object: result)], timeout: 5)
            app.terminate()
        }
    }

    func testPendingAndCollapsedCallEndKeepTheirPresentation() async throws {
        var app = try await launch(callSurface: true, environment: ["MODEMDECK_UAT_END_PENDING": "1"])
        XCTAssertTrue(app.buttons["call-end"].waitForExistence(timeout: 8))
        app.buttons["call-end"].tap()
        let status = app.staticTexts["call-ended-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 2))
        XCTAssertTrue(status.label.contains("确认"))
        let duration = app.staticTexts["call-ended-duration"].label
        capture("call-ended-pending-server-confirmation", app: app)
        try await Task.sleep(nanoseconds: 1_400_000_000)
        XCTAssertTrue(status.exists)
        XCTAssertEqual(app.staticTexts["call-ended-duration"].label, duration)
        app.buttons["call-ended-done"].tap()
        app.terminate()

        app = try await launch(callSurface: true, testAudio: true)
        XCTAssertTrue(app.buttons["call-collapse"].waitForExistence(timeout: 8))
        app.buttons["call-collapse"].tap()
        XCTAssertTrue(app.buttons["call-restore"].waitForExistence(timeout: 2))
        app.buttons["call-mini-end"].tap()
        XCTAssertTrue(app.buttons["call-mini-end"].waitForExistence(timeout: 2))
        XCTAssertEqual(app.buttons["call-mini-end"].label, "关闭结束结果")
        XCTAssertFalse(app.staticTexts["call-ended-status"].isHittable, "Collapsed call must not expand just because it ended")
        capture("call-ended-collapsed-result", app: app)
        app.buttons["call-mini-end"].tap()
    }

    func testReducedMotionEndedResultClosesWithoutAnimation() async throws {
        XCTAssertTrue(UIAccessibility.isReduceMotionEnabled, "Run this case with the disposable simulator's Reduce Motion setting enabled")
        let app = try await launch(callSurface: true, testAudio: true)
        XCTAssertTrue(app.buttons["call-end"].waitForExistence(timeout: 8))
        app.buttons["call-end"].tap()
        XCTAssertTrue(app.staticTexts["call-ended-status"].waitForExistence(timeout: 2))
        capture("call-test-ended-reduced-motion", app: app)
        app.buttons["call-ended-done"].tap()
        // XCTest snapshots are asynchronous; immediate model dismissal is
        // separately covered by the production-method Reduce Motion regression.
        XCTAssertTrue(app.staticTexts["call-ended-status"].waitForNonExistence(timeout: 3))
    }

    func testOutgoingRecordingSnapshotAndActiveToggle() async throws {
        for state in ["connecting", "ringing-out"] {
            for enabled in [false, true] {
                let app = try await launch(callSurface: true, environment: [
                    "MODEMDECK_UAT_CALL_STATE": state,
                    "MODEMDECK_UAT_RECORDING_ENABLED": enabled ? "1" : "0"
                ])
                XCTAssertTrue(app.staticTexts["call-recording-status"].waitForExistence(timeout: 5))
                XCTAssertEqual(app.staticTexts["call-recording-status"].label, enabled ? "录音已开启" : "录音已关闭")
                // Outgoing calls can change recording before they connect.
                let recording = app.buttons["call-recording"]
                XCTAssertTrue(recording.exists)
                XCTAssertEqual(recording.value as? String, enabled ? "已开启" : "已关闭")
                capture("outgoing-\(state)-recording-\(enabled ? "on" : "off")", app: app)
                app.terminate()
            }
        }
        let app = try await launch(callSurface: true)
        let recording = app.buttons["call-recording"]
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        XCTAssertTrue(recording.isHittable)
        recording.tap()
        XCTAssertTrue(app.buttons["录音中"].waitForExistence(timeout: 5))
        recording.tap()
        XCTAssertTrue(app.buttons["录音"].waitForExistence(timeout: 5))
        capture("active-recording-toggle", app: app)
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(app.buttons["call-recording"].isHittable)
            XCTAssertTrue(app.buttons["call-end"].isHittable)
            capture("active-recording-toggle-landscape", app: app)
            XCUIDevice.shared.orientation = .portrait
        }
        app.terminate()
    }

    func testCallPrimaryActionsStaySymmetricAndAvoidAnswerToEndOverlap() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        for largeText in [false, true] {
            var realCallEndFrame: CGRect?
            for testCall in [false, true] {
                func launchVisualCall(_ state: String) {
                    app.terminate()
                    app.launchEnvironment = [
                        "MODEMDECK_UAT_MODE": "1",
                        "MODEMDECK_UAT_SERVER_URL": "https://127.0.0.1:1",
                        "MODEMDECK_UAT_TOKEN": token,
                        "MODEMDECK_UAT_CALL_STATE": state,
                        "MODEMDECK_UAT_TEST_AUDIO_DYNAMIC": "1",
                        "MODEMDECK_UAT_TEST_AUDIO": testCall ? "1" : "0"
                    ]
                    app.launchArguments = largeText
                        ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
                    app.launch()
                }
                launchVisualCall("ringing")
                let answer = app.buttons["call-answer"], decline = app.buttons["call-decline"]
                XCTAssertTrue(answer.waitForExistence(timeout: 12))
                XCTAssertTrue(answer.isHittable && decline.isHittable)
                XCTAssertFalse(app.buttons["call-recording"].exists)
                XCTAssertEqual((answer.frame.midX + decline.frame.midX) / 2, app.frame.midX, accuracy: 2)
                XCTAssertEqual(answer.frame.minY, decline.frame.minY, accuracy: 2)
                XCTAssertGreaterThanOrEqual(answer.frame.width, 44)
                XCTAssertGreaterThanOrEqual(answer.frame.height, 44)
                XCTAssertLessThan(decline.frame.maxX, answer.frame.minX)
                let answerFrame = answer.frame
                capture("call-incoming-\(testCall ? "test" : "real")-\(largeText ? "accessibility" : "default")", app: app)

                launchVisualCall("active")
                let end = app.buttons["call-end"]
                XCTAssertTrue(end.waitForExistence(timeout: 12))
                XCTAssertTrue(end.isHittable)
                XCTAssertEqual(end.frame.midX, app.frame.midX, accuracy: 2)
                XCTAssertFalse(end.frame.intersects(answerFrame), "A second tap at Answer must not hit End")
                XCTAssertTrue(app.frame.contains(end.frame), "Primary actions must remain inside the screen")
                if let realCallEndFrame {
                    XCTAssertEqual(end.frame.minY, realCallEndFrame.minY, accuracy: 2, "Test calls share the real-call primary action region")
                    XCTAssertEqual(end.frame.width, realCallEndFrame.width, accuracy: 2)
                } else { realCallEndFrame = end.frame }
                if !testCall {
                    // The call stage's own scroll view, not a page's list behind the call. The frame of a control in it
                    // includes what the edge of the scroll view cuts off, which is neither seen nor tapped.
                    let stage = app.scrollViews.containing(.button, identifier: "call-keypad").firstMatch
                    XCTAssertLessThan(stage.frame.maxY, end.frame.minY, "Nothing may come up against End")
                    for control in [app.buttons["call-keypad"], app.buttons["call-recording"]] {
                        for _ in 0..<3 where !stage.frame.contains(control.frame) { stage.swipeUp() }
                        XCTAssertTrue(stage.frame.contains(control.frame) && control.isHittable, "Every control can be brought into view in whole")
                    }
                }
                capture("call-active-\(testCall ? "test" : "real")-\(largeText ? "accessibility" : "default")", app: app)
            }
        }
        app.terminate()
    }

    func testRotationPreservesConversationAndDraft() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = try await launch()
        section(app, "messages").tap()
        app.buttons["message-\(threadID)"].tap()
        let composer = app.textViews["短信内容"]
        XCTAssertTrue(composer.waitForExistence(timeout: 6))
        composer.tap()
        composer.typeText("KEEP_THIS_UNSENT_DRAFT")
        let draft = app.descendants(matching: .any).matching(
            NSPredicate(format: "value CONTAINS %@", "KEEP_THIS_UNSENT_DRAFT")
        ).firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 3))
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            let expectedLandscape = orientation == .landscapeLeft
            let rotated = NSPredicate { _, _ in (app.frame.width > app.frame.height) == expectedLandscape }
            await fulfillment(of: [XCTNSPredicateExpectation(predicate: rotated, object: app)], timeout: 8)
            XCTAssertTrue(draft.waitForExistence(timeout: 5), "Rotation must retain the visible conversation and draft")
            XCTAssertFalse(app.staticTexts["选择对话"].exists)
            capture(expectedLandscape ? "fixed-draft-landscape" : "fixed-draft-portrait", app: app)
        }
    }

    func testSplitConversationSurvivesCompactRotation() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = try await launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = NSPredicate { _, _ in app.frame.width > app.frame.height }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: landscape, object: app)], timeout: 8)
        section(app, "messages").tap()
        app.buttons["message-\(threadID)"].tap()
        let composer = app.textViews["短信内容"]
        XCTAssertTrue(composer.waitForExistence(timeout: 6))
        composer.tap()
        composer.typeText("SPLIT_DRAFT")
        XCUIDevice.shared.orientation = .portrait
        let portrait = NSPredicate { _, _ in app.frame.width < app.frame.height }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: portrait, object: app)], timeout: 8)
        XCTAssertTrue(app.descendants(matching: .any).matching(
            NSPredicate(format: "value CONTAINS %@", "SPLIT_DRAFT")
        ).firstMatch.waitForExistence(timeout: 6))
        capture("fixed-split-to-compact-draft", app: app)
    }

    /// Needs an iPad that is single-column in portrait (iPad Air 11-inch, 820pt) and two-column in landscape.
    func testOpenConversationCrossesBetweenOneAndTwoColumns() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = try await launch()
        XCUIDevice.shared.orientation = .portrait
        let portrait = NSPredicate { _, _ in app.frame.width < app.frame.height }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: portrait, object: app)], timeout: 8)
        try XCTSkipIf(sideBySide(app), "Portrait must be single-column on this device")
        section(app, "messages").tap()
        let row = app.buttons["message-\(threadID)"]
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        row.tap()
        XCTAssertTrue(backButton(app).waitForExistence(timeout: 5))

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = NSPredicate { _, _ in app.frame.width > app.frame.height }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: landscape, object: app)], timeout: 8)
        // The pushed conversation becomes the side-by-side selection, not a page over a placeholder.
        XCTAssertTrue(app.textViews["短信内容"].waitForExistence(timeout: 6))
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        XCTAssertTrue(row.isSelected, "The open conversation must be selected in the list")
        XCTAssertFalse(app.staticTexts["选择对话"].exists)
        capture("fixed-compact-to-split-selection", app: app)

        XCUIDevice.shared.orientation = .portrait
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: portrait, object: app)], timeout: 8)
        XCTAssertTrue(app.textViews["短信内容"].waitForExistence(timeout: 6), "Folding back keeps the conversation open")
        XCTAssertTrue(backButton(app).exists)
    }

    /// Whether the window is wide enough for the list and its detail side by side.
    private func sideBySide(_ app: XCUIApplication) -> Bool { app.frame.width >= 900 }

    /// Turns the iPad and waits until the window has the new shape.
    private func rotate(_ app: XCUIApplication, to orientation: UIDeviceOrientation) async {
        XCUIDevice.shared.orientation = orientation
        let wide = orientation.isLandscape
        let turned = NSPredicate { _, _ in (app.frame.width > app.frame.height) == wide }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: turned, object: app)], timeout: 8)
    }

    /// VoiceOver says who and what it was first, then when, in the standard and in very large text. The marks at the end
    /// are said in words, and only once.
    func testRowsAreReadInOneOrder() async throws {
        for size in ["L", "AccessibilityXL"] {
            let app = try await launch(waitForActivity: false, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategory\(size)"])
            func assertRead(_ row: XCUIElement, _ parts: [String], line: UInt = #line) {
                XCTAssertTrue(row.waitForExistence(timeout: 5), line: line)
                let places = parts.map { row.label.range(of: $0)?.lowerBound }
                XCTAssertFalse(places.contains(nil), "\(size): \(row.label) lacks one of \(parts)", line: line)
                XCTAssertEqual(places.compactMap(\.self), places.compactMap(\.self).sorted(), "\(size): \(row.label)", line: line)
                XCTAssertNil(row.label.range(of: "wave|star|favorite|收藏|波形", options: [.regularExpression, .caseInsensitive]), "\(size): \(row.label)", line: line)
            }
            section(app, "messages").tap()
            let message = app.buttons["message-\(threadID)"]
            assertRead(message, ["示例联系人", "第三条未读 UAT 消息。", "8/9"])
            XCTAssertTrue((message.value as? String)?.contains("已收藏") == true)
            section(app, "calls").tap()
            assertRead(app.buttons["call-uat-call-example"], ["示例联系人", "呼入", "+1 202 555 0101", "8/9", "有录音"])
        }
    }

    /// Very large text gets more room beside the detail; with the standard sizes the list stays as wide as it was.
    func testListIsWiderWithVeryLargeText() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        defer { XCUIDevice.shared.orientation = .portrait }
        for (size, width) in [("L", 320), ("AccessibilityL", 480)] as [(String, CGFloat)] {
            let app = try await launch(arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategory\(size)"])
            await rotate(app, to: .landscapeLeft)
            if app.buttons["ToggleSidebar"].firstMatch.exists { app.buttons["ToggleSidebar"].firstMatch.tap() }
            section(app, "messages").tap()
            let row = app.buttons["message-\(threadID)"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertEqual(row.frame.width, width, "Text size \(size)")
            capture("list-width-\(size)", app: app)
        }
    }

    func testChoosingSomeoneElseReplacesEverythingBesideTheList() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = try await launch(configuration: ["secondContact": true])
        await rotate(app, to: .landscapeLeft)
        defer { XCUIDevice.shared.orientation = .portrait }
        let play = app.buttons["播放录音"]
        let composer = app.textViews["短信内容"]

        section(app, "calls").tap()
        let recorded = app.buttons["call-uat-call-example"]
        let missed = app.buttons["call-uat-call-missed"]
        XCTAssertTrue(recorded.waitForExistence(timeout: 5))
        recorded.tap()
        let segment = app.scrollViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", "录音片段 1")).firstMatch
        XCTAssertTrue(segment.waitForExistence(timeout: 5))
        segment.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        missed.tap()
        XCTAssertTrue(play.waitForNonExistence(timeout: 4), "The recording of the previous call must not stay beside the new one")
        XCTAssertTrue(app.navigationBars.staticTexts["+1 202 555 0103"].waitForExistence(timeout: 3))

        contentButton(app, "短信").tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        recorded.tap()
        XCTAssertTrue(composer.waitForNonExistence(timeout: 4), "Nobody may write to the person chosen before")
        XCTAssertTrue(app.navigationBars.staticTexts["示例联系人"].waitForExistence(timeout: 3))

        section(app, "contacts").tap()
        let first = app.buttons["contact-uat-contact-example"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        contentButton(app, "短信").tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        app.buttons["contact-uat-contact-second"].tap()
        XCTAssertTrue(composer.waitForNonExistence(timeout: 4), "Nobody may write to the person chosen before")
        XCTAssertTrue(app.navigationBars.staticTexts["第二个测试联系人"].waitForExistence(timeout: 3))
        capture("split-detail-follows-selection", app: app)
    }

    /// Needs an iPad that is single-column in portrait (iPad Pro 11-inch) and two-column in landscape.
    func testOpenPagesStayOpenWhenTheLayoutChanges() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = try await launch()
        try XCTSkipIf(sideBySide(app), "Portrait must be single-column on this device")
        defer { XCUIDevice.shared.orientation = .portrait }
        let play = app.buttons["播放录音"]
        let composer = app.textViews["短信内容"]
        let segment = app.scrollViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", "录音片段 1")).firstMatch

        await rotate(app, to: .landscapeLeft)
        section(app, "calls").tap()
        let call = app.buttons["call-uat-call-example"]
        XCTAssertTrue(call.waitForExistence(timeout: 5))
        call.tap()
        XCTAssertTrue(segment.waitForExistence(timeout: 5))
        segment.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        await rotate(app, to: .portrait)
        XCTAssertTrue(play.waitForExistence(timeout: 5), "A recording that is open stays open when the iPad is turned")
        capture("rotation-keeps-recording-portrait", app: app)
        await rotate(app, to: .landscapeLeft)
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        XCTAssertTrue(call.isSelected, "The call whose recording is open is the one selected in the list")
        await rotate(app, to: .portrait)
        backButton(app).tap()
        XCTAssertTrue(segment.waitForExistence(timeout: 5), "Back returns to the call, then to the list")
        backButton(app).tap()
        XCTAssertTrue(call.waitForExistence(timeout: 5))

        section(app, "contacts").tap()
        let contact = app.buttons["contact-uat-contact-example"]
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        contact.tap()
        contentButton(app, "短信").tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        await rotate(app, to: .landscapeLeft)
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "A conversation opened from a contact stays open")
        XCTAssertTrue(contact.isSelected)
        await rotate(app, to: .portrait)
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        capture("rotation-keeps-conversation-portrait", app: app)
        backButton(app).tap()
        XCTAssertTrue(contentButton(app, "短信").waitForExistence(timeout: 5), "Back returns to the contact")

        section(app, "calls").tap()
        app.buttons["录音管理"].firstMatch.tap()
        let recording = app.buttons["recording-uat-recording-example"]
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        recording.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        await rotate(app, to: .landscapeLeft)
        XCTAssertTrue(play.waitForExistence(timeout: 5), "A recording opened from Recordings stays open")
        XCTAssertTrue(recording.isSelected)
        await rotate(app, to: .portrait)
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        backButton(app).tap()
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
    }

    func testWhatAPageHoldsSurvivesALayoutChange() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = try await launch()
        try XCTSkipIf(sideBySide(app), "Portrait must be single-column on this device")
        defer { XCUIDevice.shared.orientation = .portrait }

        section(app, "calls").tap()
        let recorded = app.buttons["call-uat-call-example"]
        XCTAssertTrue(recorded.waitForExistence(timeout: 5))
        recorded.tap()
        app.scrollViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", "录音片段 1")).firstMatch.tap()
        XCTAssertTrue(app.buttons["播放录音"].waitForExistence(timeout: 5))
        app.buttons["播放录音"].tap()
        let pause = app.buttons["暂停"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        await rotate(app, to: .landscapeLeft)
        XCTAssertTrue(pause.waitForExistence(timeout: 5), "Turning the iPad must not stop the recording")
        app.buttons["call-uat-call-missed"].tap()
        XCTAssertTrue(pause.waitForNonExistence(timeout: 4))
        recorded.tap()
        app.scrollViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", "录音片段 1")).firstMatch.tap()
        XCTAssertTrue(app.buttons["播放录音"].waitForExistence(timeout: 5), "Leaving the recording stops it")

        app.buttons["call-uat-call-missed"].tap()
        contentButton(app, "短信").tap()
        let composer = app.textViews["短信内容"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("KEEP_NEW_PEER_TEXT")
        await rotate(app, to: .portrait)
        let typed = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS %@", "KEEP_NEW_PEER_TEXT")).firstMatch
        XCTAssertTrue(typed.waitForExistence(timeout: 5), "Text to a number without a conversation stays as well")
        backButton(app).tap()
        backButton(app).tap()

        section(app, "contacts").tap()
        app.buttons["新建联系人"].tap()
        let name = app.textFields["姓名"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Half typed")
        await rotate(app, to: .landscapeLeft)
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The form stays open")
        XCTAssertEqual(name.value as? String, "Half typed")
        capture("rotation-keeps-contact-form", app: app)
    }

    /// Side by side, deleting what is open closes it, with every page opened from it. A filter only hides it.
    func testDeletingWhatIsOpenClosesItBesideTheList() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = try await launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        await rotate(app, to: .landscapeLeft)
        func delete(_ row: XCUIElement) {
            row.swipeLeft()
            app.buttons["删除"].firstMatch.tap()
            app.alerts.buttons["删除"].tap()
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        }

        // Read, it leaves the unread conversations, but the user is still reading it.
        section(app, "messages").tap()
        app.buttons["未读"].firstMatch.tap()
        let conversation = app.buttons["message-\(threadID)"], composer = app.textViews["短信内容"]
        XCTAssertTrue(conversation.waitForExistence(timeout: 5))
        conversation.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 6))
        XCTAssertTrue(conversation.waitForNonExistence(timeout: 8))
        XCTAssertTrue(composer.exists, "Hidden by the filter, not gone")
        app.buttons["全部"].firstMatch.tap()
        delete(conversation)
        XCTAssertTrue(app.staticTexts["选择对话"].waitForExistence(timeout: 3))
        capture("deleted-conversation", app: app)

        // One that only this app has, until a message is sent from the page beside the list.
        section(app, "calls").tap()
        app.buttons["call-uat-call-missed"].tap()
        contentButton(app, "短信").tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("first #fail")
        app.buttons["发送"].tap()
        backButton(app).tap()
        section(app, "messages").tap()
        func begun(_ text: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'message-' AND label CONTAINS %@", text)).firstMatch
        }
        XCTAssertTrue(begun("first #fail").waitForExistence(timeout: 5))
        begun("first #fail").tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("second")
        app.buttons["发送"].tap()
        XCTAssertTrue(begun("second").waitForExistence(timeout: 6))
        XCTAssertTrue(begun("second").isSelected, "The list shows what is open")
        capture("begun-conversation", app: app)
        delete(begun("second"))
        XCTAssertTrue(app.staticTexts["选择对话"].waitForExistence(timeout: 3))

        section(app, "contacts").tap()
        let contact = app.buttons["contact-uat-contact-example"]
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        contact.tap()
        contentButton(app, "短信").tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        delete(contact)
        XCTAssertTrue(app.staticTexts["选择联系人"].waitForExistence(timeout: 3), "Nobody is left to write to")
        XCTAssertFalse(composer.exists)
        capture("deleted-contact", app: app)

        section(app, "calls").tap()
        app.buttons["录音管理"].firstMatch.tap()
        let recording = app.buttons["recording-uat-recording-example"]
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        recording.tap()
        app.buttons["播放录音"].tap()
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 5))
        delete(recording)
        XCTAssertTrue(app.staticTexts["选择录音"].waitForExistence(timeout: 3))

        // In one column nothing that was deleted is left open either.
        await rotate(app, to: .portrait)
        for name in ["calls", "contacts", "messages"] {
            section(app, name).tap()
            XCTAssertFalse(app.staticTexts["条目已不可用"].waitForExistence(timeout: 1), name)
        }
    }

    /// Whatever lies over the page, tapping a message notification shows its conversation.
    func testNotificationShowsItsConversationWhileSettingsAreOpen() async throws {
        let app = try await launch(environment: ["MODEMDECK_UAT_NOTIFICATION_THREAD": threadID])
        app.buttons["open-settings"].firstMatch.tap()
        let done = app.buttons["settings-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        app.activate()
        let composer = app.textViews["短信内容"]
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        XCTAssertTrue(done.waitForNonExistence(timeout: 3) && composer.isHittable, "Settings still cover it")
        capture("notification-over-settings", app: app)
    }

    /// The Chinese keyboard confirms letters as they were typed. After that the field still shows what the app has:
    /// what was sent does not stay in it, as the next message would then start with it.
    func testComposerFollowsTheAppAfterTheChineseKeyboardConfirmsLetters() async throws {
        let app = try await launch(configuration: ["bouncedReply": true], arguments: ["-AppleLanguages", "(zh-Hans)"])
        defer { XCUIDevice.shared.orientation = .portrait }
        if UIDevice.current.userInterfaceIdiom == .pad { await rotate(app, to: .landscapeLeft) }
        section(app, "messages").tap()
        app.buttons["message-\(threadID)"].tap()
        let composer = app.textViews["短信内容"]
        XCTAssertTrue(composer.waitForExistence(timeout: 6))
        composer.tap()
        func isEmpty() -> Bool { (composer.value as? String ?? "").isEmpty }
        func type(_ word: String, confirm: Bool = true) {
            for letter in word { app.keys[String(letter)].tap() }
            if confirm { app.keyboards.buttons["确认"].tap() }
        }
        // Sent before they are confirmed, the letters must leave the keyboard as well.
        var letters: [TimeInterval] = [], sends: [TimeInterval] = []
        for (word, confirm) in [("wifi", true), ("vpn", true), ("ok", true), ("wo", false), ("sim", true)] {
            let typing = Date()
            type(word, confirm: confirm)
            letters.append(Date().timeIntervalSince(typing) / Double(word.count + (confirm ? 1 : 0)))
            let sending = Date(), bubble = app.staticTexts[word]
            app.buttons["发送"].tap()
            // `waitForExistence` looks only once a second.
            while !(bubble.exists && isEmpty()), Date().timeIntervalSince(sending) < 8 {}
            sends.append(Date().timeIntervalSince(sending))
            XCTAssertTrue(bubble.exists, word)
            XCTAssertTrue(isEmpty(), "\(word) stays in the field")
            XCTAssertTrue(app.keyboards.firstMatch.exists)
        }
        XCTAssertLessThan(sends.min()!, letters.min()! + 1, "Sending holds up the app")
        capture("chinese-keyboard-sent", app: app)

        // A message that did not go out is taken back before what is typed.
        type("ok")
        app.staticTexts["退回来的 UAT 短信"].firstMatch.press(forDuration: 1)
        XCTAssertTrue(app.buttons["编辑"].waitForExistence(timeout: 3))
        app.buttons["编辑"].tap()
        let both = app.descendants(matching: .any).matching(NSPredicate(format: "value == %@", "退回来的 UAT 短信\nok")).firstMatch
        XCTAssertTrue(both.waitForExistence(timeout: 5), "Otherwise something would be sent that the field does not show")
        capture("chinese-keyboard-taken-back", app: app)
    }

    /// On a hardware keyboard, Return keeps the letters that the Chinese keyboard is composing, and the next one starts a
    /// new line. Neither ends the editing.
    func testReturnOnAHardwareKeyboardKeepsWhatIsComposed() async throws {
        let app = try await launch(arguments: ["-AppleLanguages", "(zh-Hans)"])
        section(app, "messages").tap()
        app.buttons["message-\(threadID)"].tap()
        let composer = app.textViews["短信内容"]
        XCTAssertTrue(composer.waitForExistence(timeout: 6))
        composer.tap()
        for letter in "wifi" { app.keys[String(letter)].tap() }
        app.typeKey("\n", modifierFlags: [])
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(composer.value as? String, "wifi")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        app.typeKey("\n", modifierFlags: [])
        app.typeKey("1", modifierFlags: [])
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(composer.value as? String, "wifi\n1")
        capture("hardware-return", app: app)
    }

    /// The offline notice and a collapsed call, together, on a list and on the pages opened from it.
    func testNoticesCoverNothing() async throws {
        let app = try await launch(configuration: ["moreContacts": 30], callSurface: true)
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(app.buttons["call-collapse"].waitForExistence(timeout: 12))
        app.buttons["call-collapse"].tap()
        let call = app.buttons["call-restore"]
        XCTAssertTrue(call.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["activity-message-\(threadID)"].waitForExistence(timeout: 20))
        _ = try await fixture("/__uat/connectivity", body: ["online": false])
        let offline = app.otherElements["connection-offline"]

        /// The page's own controls stay clear of both notices, which do not touch each other either.
        func assertClear(_ page: String, _ controls: [XCUIElement], file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(app.otherElements.matching(identifier: "connection-offline").count, 1, "\(page): one offline notice", file: file, line: line)
            XCTAssertEqual(app.buttons.matching(identifier: "call-restore").count, 1, "\(page): one call bar", file: file, line: line)
            // What is drawn of the notice, 34 pt; the button in it can also be touched below that.
            let middle = offline.staticTexts["暂时离线 · 自动重连中"].frame.midY
            let notice = CGRect(x: offline.frame.minX, y: middle - 17, width: offline.frame.width, height: 34)
            for control in controls {
                XCTAssertTrue(control.exists, "\(page): \(control) is missing", file: file, line: line)
                let frame = control.frame.insetBy(dx: 1, dy: 1)
                XCTAssertFalse(frame.intersects(notice), "\(page): the offline notice covers \(control)", file: file, line: line)
                XCTAssertFalse(frame.intersects(call.frame), "\(page): the call covers \(control)", file: file, line: line)
                XCTAssertTrue(control.isHittable, "\(page): \(control) cannot be tapped", file: file, line: line)
            }
            XCTAssertFalse(offline.frame.intersects(call.frame), file: file, line: line)
        }

        // Turned sideways the iPad shows both columns: the notices belong to the list, once.
        for wide in UIDevice.current.userInterfaceIdiom == .pad ? [false, true] : [false] {
            if wide { await rotate(app, to: .landscapeLeft) }
            section(app, "contacts").tap()
            XCTAssertTrue(app.buttons["contact-uat-contact-example"].waitForExistence(timeout: 5))
            XCTAssertTrue(offline.waitForExistence(timeout: 12))
            assertClear("contacts", [app.buttons["open-settings"].firstMatch, app.buttons["新建联系人"],
                                     app.buttons["contact-uat-contact-example"], section(app, "home"), section(app, "calls")])
            capture("notices-list-\(wide ? "wide" : "tall")", app: app)
            let last = app.buttons["contact-uat-contact-more-30"]
            // The sidebar beside the list shows or not as iPadOS likes, so the list itself says where it is.
            let column = app.buttons["contact-uat-contact-example"].frame.midX / app.frame.width
            var end: CGFloat?
            for _ in 0..<15 {
                app.coordinate(withNormalizedOffset: CGVector(dx: column, dy: 0.7))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: column, dy: 0.25)))
                let position = last.exists ? last.frame.minY : nil
                if let position, position == end { break }
                end = position
            }
            assertClear("end of contacts", [last])
            capture("notices-list-end-\(wide ? "wide" : "tall")", app: app)

            if wide {
                // A page pushed beside the list leaves the notices, and the tabs, to the list.
                section(app, "calls").tap()
                let recorded = app.buttons["call-uat-call-example"]
                XCTAssertTrue(recorded.waitForExistence(timeout: 5))
                recorded.tap()
                app.scrollViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", "录音片段 1")).firstMatch.tap()
                XCTAssertTrue(app.buttons["播放录音"].waitForExistence(timeout: 5))
                assertClear("recording beside the list", [recorded, backButton(app), section(app, "home")])
                capture("notices-pushed-beside-list", app: app)
            }

            section(app, "messages").tap()
            let row = app.buttons["message-\(threadID)"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            assertClear("messages", [app.buttons["open-settings"].firstMatch, app.buttons["新建短信"], app.buttons["未读"], row])
            row.tap()
            // The draft typed in the first round is still there in the second.
            let typed = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS %@", "写得了字")).firstMatch
            let composer = wide ? typed : app.textViews["短信内容"]
            XCTAssertTrue(composer.waitForExistence(timeout: 6))
            let more = app.buttons["detail-more-actions"].firstMatch
            assertClear("conversation", wide ? [more, composer, row] : [backButton(app), more, composer])
            composer.tap()
            if !wide { composer.typeText("写得了字") }
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
            XCTAssertTrue(typed.waitForExistence(timeout: 4), "During a call a message can still be written")
            assertClear("conversation while typing", wide ? [typed] : [backButton(app), typed])
            if !wide { XCTAssertLessThanOrEqual(call.frame.maxY, typed.frame.minY, "The call sits above the composer") }
            capture("notices-conversation-typing-\(wide ? "wide" : "tall")", app: app)
            if !wide { backButton(app).tap() }
        }
    }

    func testShortConversationStartsAtTheTopDuringACall() async throws {
        let app = try await launch(callSurface: true)
        XCTAssertTrue(app.buttons["call-collapse"].waitForExistence(timeout: 12))
        app.buttons["call-collapse"].tap()
        XCTAssertTrue(app.buttons["call-restore"].waitForExistence(timeout: 4))
        section(app, "messages").tap()
        app.buttons["message-uat-line-a:UAT-SERVICE"].tap()
        let only = app.staticTexts["未绑定发送方 UAT 消息。"]
        XCTAssertTrue(only.waitForExistence(timeout: 5))
        XCTAssertLessThan(only.frame.minY, app.navigationBars.firstMatch.frame.maxY + 100, "The message floats in the page")
        capture("short-conversation-during-call", app: app)
    }

    /// Missed calls in a row from one number share a row in every list, and what is done to the row is done to all of them.
    /// Whoever opens it has seen every missed call from that number, and all the counters say so.
    func testMissedCallsInARowShareARow() async throws {
        let app = try await launch(configuration: ["missedAgain": true])
        let unseen = app.buttons["recent-calls-missed"], recent = app.buttons["activity-call-uat-call-missed"]
        func waitUntil(_ element: XCUIElement, says text: String, line: UInt = #line) async {
            let told = NSPredicate { _, _ in element.exists && element.label.contains(text) }
            await fulfillment(of: [XCTNSPredicateExpectation(predicate: told, object: nil)], timeout: 8)
            XCTAssertTrue(element.label.contains(text), element.label, line: line)
        }
        /// When the calls were that the open page is about.
        func times() -> Int { app.scrollViews.staticTexts.matching(NSPredicate(format: "label CONTAINS '2026' AND label CONTAINS ':'")).firstMatch.label.split(separator: "\n").count }
        await waitUntil(unseen, says: "新未接来电")
        XCTAssertTrue(unseen.label.contains("4"), unseen.label)
        await waitUntil(recent, says: "+1 202 555 0103，3 通")
        XCTAssertTrue(app.buttons["activity-call-uat-missed-before"].exists, "The call in between parts them")
        capture("missed-again-home", app: app)
        recent.tap()
        XCTAssertTrue(app.staticTexts["未接来电"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(times(), 3)
        capture("missed-again-detail", app: app)
        if !sideBySide(app) { backButton(app).tap() }
        await waitUntil(unseen, says: "0")

        section(app, "calls").tap()
        let shared = app.buttons["call-uat-call-missed"], all = app.buttons["call-uat-missed-before"]
        await waitUntil(shared, says: "3 通")
        app.buttons["未接"].firstMatch.tap()
        await waitUntil(all, says: "4 通")
        XCTAssertFalse(shared.exists, "What the filter leaves next to each other shares a row")
        all.tap()
        XCTAssertTrue(app.staticTexts["未接来电"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(times(), 4, "The page is about the calls that the row stands for")
        if !sideBySide(app) { backButton(app).tap() }
        all.swipeLeft()
        app.buttons["删除"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["“+1 202 555 0103”的 4 通未接来电将被永久删除。"].waitForExistence(timeout: 3))
        capture("missed-again-delete", app: app)
        app.alerts.buttons["删除"].tap()
        XCTAssertTrue(all.waitForNonExistence(timeout: 5))
        let left = (try await fixture("/__uat/state"))["calls"] as? [[String: Any]] ?? []
        XCTAssertEqual(Set(left.compactMap { $0["id"] as? String }), ["uat-call-example", "uat-called-back", "uat-call-screened"])
    }

    /// A card on Home opens its list once. What is opened in Calls after that stays open, and the list as it is, also when
    /// the device is turned or folded while another tab shows.
    func testCardOnHomeOpensItsListOnce() async throws {
        let app = try await launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        /// An iPad has two columns in landscape, an open iPhone Duo in portrait, where only the window tells its width.
        func turn(untilSideBySide wanted: Bool) async throws -> Bool {
            for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
                XCUIDevice.shared.orientation = orientation
                for _ in 0..<12 {
                    if (app.windows.firstMatch.frame.width >= 900) == wanted { return true }
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            return false
        }
        let twoColumns = try await turn(untilSideBySide: true)
        try XCTSkipUnless(twoColumns, "Only a device with both layouts builds its pages anew")
        let missed = app.buttons["call-uat-call-missed"], answered = app.buttons["call-uat-call-example"]
        app.buttons["recent-calls-missed"].tap()
        XCTAssertTrue(missed.waitForExistence(timeout: 5))
        XCTAssertFalse(answered.exists)
        // A short scene has the statuses in the menu of the filters.
        let all = app.buttons["全部"].firstMatch
        if !all.exists { app.buttons["筛选"].firstMatch.tap() }
        all.tap()
        XCTAssertTrue(answered.waitForExistence(timeout: 5))
        answered.tap()
        let segment = app.scrollViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", "录音片段 1")).firstMatch
        XCTAssertTrue(segment.waitForExistence(timeout: 5))
        section(app, "messages").tap()
        let oneColumn = try await turn(untilSideBySide: false)
        XCTAssertTrue(oneColumn)
        section(app, "calls").tap()
        XCTAssertTrue(segment.waitForExistence(timeout: 5), "The call is still open")
        capture("card-opened-once", app: app)
        backButton(app).tap()
        XCTAssertTrue(answered.waitForExistence(timeout: 5), "The list still shows every call")
    }

    /// Opening missed calls has seen them. Marked as unread, they stay so while the page is open, whatever covers it or
    /// narrows the list, until one more comes in.
    func testMissedCallsMarkedAsUnreadStaySo() async throws {
        let app = try await launch()
        func unread() async throws -> Int {
            let calls = (try await fixture("/__uat/state"))["calls"] as? [[String: Any]] ?? []
            return calls.filter { $0["missed"] as? Bool == true && $0["read"] as? Bool == false }.count
        }
        func wait(for count: Int, _ message: String) async throws {
            for _ in 0..<20 where try await unread() != count { try await Task.sleep(nanoseconds: 250_000_000) }
            let now = try await unread()
            XCTAssertEqual(now, count, message)
        }
        section(app, "calls").tap()
        app.buttons["未接"].firstMatch.tap()
        let missed = app.buttons["call-uat-call-missed"], more = app.buttons["detail-more-actions"].firstMatch
        XCTAssertTrue(missed.waitForExistence(timeout: 5))
        missed.tap()
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        try await wait(for: 0, "Opening it has seen it")
        more.tap()
        app.buttons["标为未读"].firstMatch.tap()
        try await wait(for: 1, "Marked as unread")
        contentButton(app, "短信").tap()
        XCTAssertTrue(app.textViews["短信内容"].waitForExistence(timeout: 5))
        backButton(app).tap()
        XCTAssertTrue(contentButton(app, "短信").waitForExistence(timeout: 5))
        if sideBySide(app) { app.buttons["全部"].firstMatch.tap() }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try await wait(for: 1, "Coming back to the page does not open it again")

        _ = try await fixture("/__uat/configure", body: ["missedAgain": true])
        try await wait(for: 0, "One more that comes in while the page is open has been seen")
        capture("missed-again-while-open", app: app)
    }

    /// A caller can hide the number. Such a call is listed like any other, but nothing offers to reach it.
    func testCallFromAHiddenNumberCannotBeReached() async throws {
        let app = try await launch(configuration: ["hiddenCall": true])
        let call = app.buttons["activity-call-uat-call-example"], other = app.buttons["activity-call-uat-call-missed"]
        func reach() -> [XCUIElement] { ["呼叫", "短信"].map { contentButton(app, $0) } }
        XCTAssertTrue(call.waitForExistence(timeout: 5))
        XCTAssertTrue(call.label.hasPrefix("未知号码"), call.label)
        call.press(forDuration: 1)
        XCTAssertTrue(app.buttons["收藏"].waitForExistence(timeout: 3))
        XCTAssertFalse(["复制号码", "复制联系人", "呼叫", "发短信"].contains { app.buttons[$0].exists })
        capture("hidden-number-menu", app: app)
        app.buttons["收藏"].tap()

        other.tap()
        XCTAssertTrue(reach().allSatisfy { $0.waitForExistence(timeout: 5) }, "A number that is known can be reached")
        backButton(app).tap()
        call.tap()
        XCTAssertTrue(app.staticTexts["通话失败"].waitForExistence(timeout: 5), "The reason is told in words")
        XCTAssertFalse(app.staticTexts["busy"].exists)
        XCTAssertTrue(app.staticTexts["未知号码"].firstMatch.exists)
        XCTAssertFalse(reach().contains { $0.exists })
        capture("hidden-number-call", app: app)

        section(app, "calls").tap()
        app.buttons["录音管理"].firstMatch.tap()
        let recording = app.buttons["recording-uat-recording-example"]
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        XCTAssertTrue(recording.label.hasPrefix("未知号码"), recording.label)
        recording.tap()
        XCTAssertTrue(app.staticTexts["可播放"].waitForExistence(timeout: 5))
        XCTAssertFalse(reach().contains { $0.exists })
        capture("hidden-number-recording", app: app)
    }

    /// Whoever paired the app was asked about notifications at once, so Settings has nothing left to ask.
    func testPairedAppAsksForNotifications() async throws {
        let app = try await launch()
        section(app, "settings").tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "通知")).firstMatch.tap()
        let answered = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["已允许", "已关闭"])).firstMatch
        XCTAssertTrue(answered.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["允许通知"].exists)
        capture("notifications-answered", app: app)
    }

    /// A recording leaves the app as a file that says whom the call was with and when.
    func testRecordingIsSharedAsANamedFile() async throws {
        let app = try await launch()
        app.buttons["recent-calls-recorded"].tap()
        let recorded = app.buttons["call-uat-call-example"]
        XCTAssertTrue(recorded.waitForExistence(timeout: 5))
        recorded.tap()
        app.scrollViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", "录音片段 1")).firstMatch.tap()
        let share = app.buttons["分享录音"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        share.tap()
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "示例联系人 2026-08-09")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 15), "The system's sheet names the file")
        capture("share-recording", app: app)
    }

    /// From the call of a number that nobody saved, it becomes a contact or joins one, without being copied by hand.
    func testUnknownNumberIsSavedFromItsCall() async throws {
        let app = try await launch(configuration: ["secondContact": true])
        let more = app.buttons["detail-more-actions"].firstMatch
        func openMenu(of row: XCUIElement) {
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
            XCTAssertTrue(more.waitForExistence(timeout: 5))
            more.tap()
            XCTAssertTrue(app.buttons["收藏"].waitForExistence(timeout: 3))
        }
        section(app, "calls").tap()
        let stranger = app.buttons["call-uat-call-missed"], other = app.buttons["call-uat-call-screened"]
        openMenu(of: stranger)
        capture("save-number-menu", app: app)
        app.buttons["新建联系人"].firstMatch.tap()
        let name = app.textFields["姓名"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["电话号码"].value as? String, "+1 202 555 0103")
        name.tap()
        name.typeText("Neighbour")
        capture("save-number-new", app: app)
        app.buttons["保存"].tap()
        XCTAssertTrue(app.navigationBars.staticTexts["Neighbour"].waitForExistence(timeout: 5), "The open call says who it was")
        XCTAssertTrue(name.waitForNonExistence(timeout: 5))
        more.tap()
        XCTAssertTrue(app.buttons["收藏"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["新建联系人"].exists || app.buttons["加入已有联系人"].exists, "It is saved now")
        app.buttons["收藏"].tap()
        if !sideBySide(app) { backButton(app).tap() }

        openMenu(of: other)
        app.buttons["加入已有联系人"].tap()
        let example = app.buttons["add-number-uat-contact-example"], second = app.buttons["add-number-uat-contact-second"]
        XCTAssertTrue(example.waitForExistence(timeout: 5) && second.exists)
        let search = app.searchFields.matching(NSPredicate(format: "placeholderValue == %@", "搜索姓名或号码")).firstMatch
        search.tap()
        search.typeText("0102")
        XCTAssertTrue(example.waitForNonExistence(timeout: 3))
        capture("save-number-choose", app: app)
        second.tap()
        let numbers = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "电话号码"))
        XCTAssertTrue(numbers.element(boundBy: 1).waitForExistence(timeout: 5))
        XCTAssertEqual((0..<2).map { numbers.element(boundBy: $0).value as? String }, ["+1 202 555 0102", "+1 202 555 0104"])
        capture("save-number-added", app: app)
        app.buttons["保存"].tap()
        XCTAssertTrue(app.navigationBars.staticTexts["第二个测试联系人"].waitForExistence(timeout: 5))
        let contacts = (try await fixture("/__uat/state"))["contacts"] as? [[String: Any]] ?? []
        let phones = contacts.first { $0["id"] as? String == "uat-contact-second" }?["phones"] as? [[String: Any]] ?? []
        XCTAssertEqual(phones.map { $0["primary"] as? Bool }, [true, false], "The number it had stays the first one")
        if !sideBySide(app) { backButton(app).tap() }

        // The name of a sender is no number.
        section(app, "messages").tap()
        openMenu(of: app.buttons["message-uat-line-a:UAT-SERVICE"])
        XCTAssertFalse(app.buttons["新建联系人"].exists || app.buttons["加入已有联系人"].exists)
        app.buttons["收藏"].tap()
    }

    /// Whoever called is called or written back to right from the list: in Recents from the menu, in Calls from the bar.
    func testCallsAreReturnedFromTheList() async throws {
        let app = try await launch()
        let recent = app.buttons["activity-call-uat-call-missed"], composer = app.textViews["短信内容"]
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        recent.press(forDuration: 1)
        let call = app.buttons["呼叫"].firstMatch, write = app.buttons["发短信"].firstMatch
        XCTAssertTrue(call.waitForExistence(timeout: 3) && call.isEnabled)
        XCTAssertLessThan(call.frame.minY, app.buttons["复制号码"].firstMatch.frame.minY, "What is done most comes first")
        capture("reach-from-recents", app: app)
        write.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars.staticTexts["+1 202 555 0103"].exists)
        if !sideBySide(app) { backButton(app).tap() }

        section(app, "calls").tap()
        let missed = app.buttons["call-uat-call-missed"], other = app.buttons["call-uat-call-example"]
        XCTAssertTrue(missed.waitForExistence(timeout: 5))
        missed.press(forDuration: 0.65)
        XCTAssertTrue(app.staticTexts["已选择 1 项"].waitForExistence(timeout: 3))
        XCTAssertTrue(call.isEnabled && write.isEnabled)
        capture("reach-from-calls", app: app)
        other.tap()
        XCTAssertTrue(app.staticTexts["已选择 2 项"].waitForExistence(timeout: 3))
        XCTAssertFalse(call.isEnabled || write.isEnabled, "Only one can be called")
        other.tap()
        write.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars.staticTexts["+1 202 555 0103"].exists)
        XCTAssertFalse(app.staticTexts["已选择 1 项"].exists)
        capture("reach-from-calls-message", app: app)
    }

    /// There is one call at a time. While it is in the bar, nothing offers to call somebody else; once it is over, it does again.
    func testNobodyElseCanBeCalledDuringACall() async throws {
        let app = try await launch(callSurface: true)
        XCTAssertTrue(app.buttons["call-collapse"].waitForExistence(timeout: 8))
        app.buttons["call-collapse"].tap()
        let end = app.buttons["call-mini-end"], call = app.buttons["呼叫"].firstMatch, write = app.buttons["发短信"].firstMatch
        XCTAssertTrue(end.waitForExistence(timeout: 3))
        let recent = app.buttons["activity-call-uat-call-missed"]
        XCTAssertTrue(recent.waitForExistence(timeout: 20))
        recent.press(forDuration: 1)
        XCTAssertTrue(call.waitForExistence(timeout: 3))
        XCTAssertFalse(call.isEnabled)
        capture("reach-during-a-call-recents", app: app)
        write.tap()
        XCTAssertTrue(app.textViews["短信内容"].waitForExistence(timeout: 5), "Writing goes on during a call")
        if !sideBySide(app) { backButton(app).tap() }

        for (name, row) in [("messages", "message-\(threadID)"), ("contacts", "contact-uat-contact-example"), ("calls", "call-uat-call-example")] {
            section(app, name).tap()
            XCTAssertTrue(app.buttons[row].waitForExistence(timeout: 5))
            app.buttons[row].tap()
            XCTAssertTrue(call.waitForExistence(timeout: 5))
            XCTAssertFalse(call.isEnabled, name)
            if !sideBySide(app) { backButton(app).tap() }
        }
        let missed = app.buttons["call-uat-call-missed"]
        XCTAssertTrue(missed.waitForExistence(timeout: 5))
        missed.press(forDuration: 0.65)
        XCTAssertTrue(app.staticTexts["已选择 1 项"].waitForExistence(timeout: 3))
        XCTAssertTrue(write.isEnabled)
        XCTAssertFalse(call.isEnabled)
        capture("reach-during-a-call", app: app)
        end.tap()
        let over = NSPredicate { _, _ in call.isEnabled }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: over, object: nil)], timeout: 5)
        capture("reach-after-the-call", app: app)
    }

    /// A new message that is not sent yet is still there when the form is opened again.
    func testNewMessageIsKeptWhileItsFormIsClosed() async throws {
        let app = try await launch()
        section(app, "messages").tap()
        let compose = app.buttons["新建短信"].firstMatch
        let recipient = app.textFields["姓名或号码"], content = app.textViews.firstMatch
        func typed() -> [String?] { [recipient.value as? String, content.value as? String] }
        XCTAssertTrue(compose.waitForExistence(timeout: 5))
        compose.tap()
        XCTAssertTrue(recipient.waitForExistence(timeout: 5))
        recipient.tap()
        recipient.typeText("+12025550188\n")
        content.tap()
        content.typeText("half written")
        capture("new-message-half-written", app: app)
        app.buttons["关闭"].tap()
        XCTAssertTrue(recipient.waitForNonExistence(timeout: 5))
        compose.tap()
        XCTAssertTrue(recipient.waitForExistence(timeout: 5))
        XCTAssertEqual(typed(), ["+12025550188", "half written"])
        capture("new-message-again", app: app)

        app.buttons["发送短信"].tap()
        XCTAssertTrue(recipient.waitForNonExistence(timeout: 8))
        compose.tap()
        XCTAssertTrue(recipient.waitForExistence(timeout: 5))
        XCTAssertEqual(typed(), ["姓名或号码", ""], "It was sent")

        // The line is American, and does not take this for a number.
        recipient.tap()
        recipient.typeText("13800138000\n")
        app.typeText("no country")
        try await keyboardIsBack(app)
        app.buttons["发送短信"].tap()
        XCTAssertTrue(app.staticTexts["这条线路认不出这个号码，请加上 + 和国家码，例如 +86…"].waitForExistence(timeout: 8))
        XCTAssertEqual(typed(), ["13800138000", "no country"], "It can be corrected")
        capture("new-message-unreadable-number", app: app)
    }

    /// What a test types takes the keyboard of an iPad away for a moment, and a form moves along.
    private func keyboardIsBack(_ app: XCUIApplication) async throws {
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }

    /// A new message goes to its contact, also if that got another number since, and to a sender of notices in the
    /// conversation that is there already.
    func testNewMessageFollowsItsContact() async throws {
        let app = try await launch(configuration: ["contactWithTwoNumbers": true, "savedSender": true])
        let compose = app.buttons["新建短信"].firstMatch, send = app.buttons["发送短信"], recipient = app.textFields["姓名或号码"]
        func threads() async throws -> [String: String] {
            let all = (try await fixture("/__uat/state"))["threads"] as? [[String: Any]] ?? []
            return Dictionary(uniqueKeysWithValues: all.map { ($0["peer"] as? String ?? "", $0["last_content"] as? String ?? "") })
        }
        func write(_ content: String, to name: String, chosen: String) async throws {
            section(app, "messages").tap()
            XCTAssertTrue(compose.waitForExistence(timeout: 5))
            compose.tap()
            XCTAssertTrue(recipient.waitForExistence(timeout: 5))
            recipient.tap()
            // Return takes the first one that is found, and leads on to the message.
            recipient.typeText(name + "\n")
            XCTAssertTrue(app.staticTexts[chosen].waitForExistence(timeout: 5))
            app.typeText(content)
        }
        func open(_ contact: String) {
            section(app, "contacts").tap()
            let row = app.buttons["contact-\(contact)"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
        }

        try await write("UAT 改号", to: "haoma", chosen: "两个号码, 手机 · +1 202 555 0107")
        try await keyboardIsBack(app)
        app.buttons["关闭"].tap()
        XCTAssertTrue(send.waitForNonExistence(timeout: 5))
        open("uat-contact-two-numbers")
        let edit = app.buttons["编辑联系人"], number = app.textFields["电话号码"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        XCTAssertTrue(number.waitForExistence(timeout: 5))
        number.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        number.typeText(XCUIKeyboardKey.delete.rawValue + "9")
        XCTAssertEqual(number.value as? String, "+1 202 555 0109")
        app.buttons["保存"].tap()
        XCTAssertTrue(number.waitForNonExistence(timeout: 5))
        section(app, "messages").tap()
        compose.tap()
        XCTAssertTrue(app.staticTexts["两个号码, 手机 · +1 202 555 0109"].waitForExistence(timeout: 5))
        capture("recipient-number-changed", app: app)
        send.tap()
        XCTAssertTrue(send.waitForNonExistence(timeout: 8))
        var sent = try await threads()
        XCTAssertEqual(sent["+12025550109"], "UAT 改号")

        try await write("UAT 退订", to: "shiliyin", chosen: "示例银行, 手机 · 10690000005")
        try await keyboardIsBack(app)
        send.tap()
        XCTAssertTrue(send.waitForNonExistence(timeout: 8))
        sent = try await threads()
        XCTAssertEqual(sent["10690000005"], "UAT 退订")
        XCTAssertNil(sent["+8610690000005"], "It is no second conversation")
        section(app, "contacts").tap()
        if !sideBySide(app) { backButton(app).tap() }
        open("uat-contact-sender")
        app.scrollViews.buttons.matching(NSPredicate(format: "label == %@", "短信")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "您的卡已寄出")).firstMatch.waitForExistence(timeout: 5))
        capture("sender-conversation", app: app)
    }

    /// A new message finds people by name, and goes to the number that was chosen.
    func testNewMessageFindsPeople() async throws {
        let app = try await launch(configuration: ["contactWithTwoNumbers": true])
        section(app, "messages").tap()
        let compose = app.buttons["新建短信"].firstMatch, send = app.buttons["发送短信"]
        let recipient = app.textFields["姓名或号码"], content = app.textViews.firstMatch
        let found = app.buttons.matching(identifier: "recipient-suggestion"), change = app.buttons["换收件人"]
        XCTAssertTrue(compose.waitForExistence(timeout: 5))
        compose.tap()
        XCTAssertTrue(content.waitForExistence(timeout: 5))
        content.tap()
        content.typeText("UAT 见面")
        try await keyboardIsBack(app)
        recipient.tap()
        recipient.typeText("nobody")
        XCTAssertTrue(app.staticTexts["没有匹配的联系人"].waitForExistence(timeout: 3))
        XCTAssertFalse(send.exists, "A name is not a number to send to")
        capture("recipient-nobody", app: app)
        recipient.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "haoma")
        XCTAssertTrue(found.firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(found.allElementsBoundByIndex.map(\.label), ["两个号码, 手机 · +1 202 555 0107", "两个号码, 工作 · 202 555 0108"])
        capture("recipient-found", app: app)
        try await keyboardIsBack(app)
        found.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["两个号码, 手机 · +1 202 555 0107"].waitForExistence(timeout: 3))
        XCTAssertFalse(recipient.exists || found.firstMatch.exists)
        XCTAssertTrue(send.isEnabled)

        // Another one of the numbers.
        change.tap()
        XCTAssertTrue(recipient.waitForExistence(timeout: 3))
        app.typeText("202 555")
        XCTAssertTrue(found.firstMatch.waitForExistence(timeout: 3))
        try await keyboardIsBack(app)
        found.matching(NSPredicate(format: "label ENDSWITH %@", "202 555 0108")).firstMatch.tap()
        let chosen = app.staticTexts["两个号码, 工作 · 202 555 0108"]
        XCTAssertTrue(chosen.waitForExistence(timeout: 3))
        app.typeText("，明天")
        XCTAssertEqual(content.value as? String, "UAT 见面，明天", "Writing goes on right after choosing")
        capture("recipient-chosen", app: app)
        try await keyboardIsBack(app)
        app.buttons["关闭"].tap()
        XCTAssertTrue(chosen.waitForNonExistence(timeout: 5))
        compose.tap()
        XCTAssertTrue(chosen.waitForExistence(timeout: 5))

        send.tap()
        XCTAssertTrue(chosen.waitForNonExistence(timeout: 8))
        let threads = (try await fixture("/__uat/state"))["threads"] as? [[String: Any]] ?? []
        XCTAssertEqual(threads.first?["peer"] as? String, "+12025550108", "With its country, whichever SIM sends it")
        XCTAssertEqual(threads.first?["last_content"] as? String, "UAT 见面，明天")

        // The contact leads to the same conversation, though the number was saved without its country.
        section(app, "contacts").tap()
        let person = app.buttons["contact-uat-contact-two-numbers"]
        XCTAssertTrue(person.waitForExistence(timeout: 5))
        person.tap()
        let write = app.scrollViews.buttons.matching(NSPredicate(format: "label == %@", "短信"))
        XCTAssertTrue(write.firstMatch.waitForExistence(timeout: 5))
        write.element(boundBy: 1).tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "UAT 见面，明天")).firstMatch.waitForExistence(timeout: 5))
        capture("contact-conversation", app: app)
    }

    /// Marking everything read cannot be undone, so it asks first, with the number of conversations it will mark.
    func testMarkingEverythingReadAsksFirst() async throws {
        let app = try await launch(configuration: ["shortUnreadThread": true])
        section(app, "messages").tap()
        let row = app.buttons["message-\(threadID)"], other = app.buttons["message-uat-line-a:UAT-SERVICE"]
        func unread() -> [Bool] { [row, other].map { ($0.value as? String)?.hasPrefix("未读") == true } }
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.buttons["全部标为已读"].tap()
        let asksForBoth = app.alerts["把 2 段对话标为已读？"]
        XCTAssertTrue(asksForBoth.waitForExistence(timeout: 3))
        capture("mark-read-asks", app: app)
        asksForBoth.buttons["取消"].tap()
        XCTAssertEqual(unread(), [true, true])

        // A filter narrows what is marked, and the number with it.
        let filter = app.buttons["collection-filters"]
        filter.tap()
        app.buttons["仅收藏"].tap()
        XCTAssertTrue(other.waitForNonExistence(timeout: 3))
        app.buttons["将显示的对话标为已读"].tap()
        let asksForOne = app.alerts["把 1 段对话标为已读？"]
        XCTAssertTrue(asksForOne.waitForExistence(timeout: 3))
        asksForOne.buttons["标为已读"].tap()
        let read = NSPredicate(format: "value BEGINSWITH %@", "已读")
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: read, object: row)], timeout: 5)
        filter.tap()
        app.buttons["仅收藏"].tap()
        XCTAssertTrue(other.waitForExistence(timeout: 3))
        XCTAssertEqual(unread(), [false, true], "The conversation that the filter hides stays unread")
    }

    /// While calls are declined for the whole account, Home says so on top, wherever that was changed.
    func testHomeSaysThatDoNotDisturbIsOn() async throws {
        var app = try await launch()
        func notice(_ app: XCUIApplication) -> XCUIElement { app.staticTexts["免打扰已开，来电会自动拒接"] }
        XCTAssertFalse(notice(app).exists)
        capture("calls-received", app: app)
        app.buttons["incoming-call-mode"].tap()
        // A tap on a menu that is still opening does nothing.
        XCTAssertTrue(app.buttons["免打扰"].waitForExistence(timeout: 3))
        try await Task.sleep(nanoseconds: 700_000_000)
        app.buttons["免打扰"].tap()
        XCTAssertTrue(notice(app).waitForExistence(timeout: 5))
        XCTAssertLessThan(notice(app).frame.midY, app.staticTexts["我的线路"].frame.midY)
        capture("calls-declined", app: app)
        app.buttons["关闭"].tap()
        XCTAssertTrue(notice(app).waitForNonExistence(timeout: 5))

        // Somebody turns it on in another place.
        _ = try await fixture("/__uat/configure", body: ["doNotDisturb": true])
        XCTAssertTrue(notice(app).waitForExistence(timeout: 10))

        // A member is told as well, but cannot turn it off.
        app = try await launch(configuration: ["role": "member", "doNotDisturb": true])
        XCTAssertTrue(notice(app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["关闭"].exists)
        XCTAssertFalse(app.buttons["incoming-call-mode"].exists)
        capture("calls-declined-member", app: app)
    }

    /// Settings does not promise that calls ring while do-not-disturb is on, to the administrator or to a member.
    func testSettingsSayThatCallsDoNotRingInDoNotDisturb() async throws {
        for (role, on) in [("admin", false), ("admin", true), ("member", true)] {
            let app = try await launch(configuration: ["role": role, "doNotDisturb": on])
            if on { XCTAssertTrue(app.staticTexts["免打扰已开，来电会自动拒接"].waitForExistence(timeout: 10)) }
            section(app, "settings").tap()
            for page in ["通知", "来电与音频"] {
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", page)).firstMatch.tap()
                func says(_ text: String) -> XCUIElement { app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch }
                XCTAssertTrue(says(on ? "免打扰开着，来电不响铃" : "响铃").waitForExistence(timeout: 5), "\(role), \(page)")
                XCTAssertEqual(says("照样响铃").exists || says("一样响铃").exists, !on, "\(role), \(page)")
                if on { capture("do-not-disturb-\(role)-\(page == "通知" ? "notifications" : "calls")", app: app) }
                backButton(app).tap()
            }
        }
    }

    /// A message that did not go out looks and works the same, whether the server remembers it or only this app.
    func testMessageThatDidNotGoOutIsMarkedAndSentAgain() async throws {
        let app = try await launch(configuration: ["messagesRead": true, "bouncedReply": true])
        func says(_ row: XCUIElement, _ state: String, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(row.waitForExistence(timeout: 20), file: file, line: line)
            XCTAssertTrue(row.label.contains("\(state), \(text)"), row.label, file: file, line: line)
        }
        /// A message of mine that reads like this, with what stands below it.
        func message(_ text: String, _ state: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "发出, \(text)", ", \(state)")).firstMatch
        }
        let recent = app.buttons["activity-message-\(threadID)"], row = app.buttons["message-\(threadID)"]
        func write(_ text: String) {
            let composer = app.textViews["短信内容"]
            XCTAssertTrue(composer.waitForExistence(timeout: 5))
            composer.tap()
            composer.typeText(text)
            app.buttons["发送"].tap()
        }

        says(recent, "未送达", "退回来的 UAT 短信")
        capture("unsent-recents", app: app)
        section(app, "messages").tap()
        says(row, "未送达", "退回来的 UAT 短信")
        capture("unsent-list", app: app)

        // The server remembers this one. It goes out as a new message, after which nothing is left to do about the old one.
        row.tap()
        XCTAssertTrue(message("退回来的 UAT 短信", "未送达 · 轻点重试").waitForExistence(timeout: 6))
        capture("unsent-remembered", app: app)
        // The line itself is small, so the lower edge of the bubble counts as well.
        let text = app.staticTexts["退回来的 UAT 短信"].firstMatch.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: text.midX, dy: text.maxY + 5)).tap()
        XCTAssertTrue(message("退回来的 UAT 短信", "已发送").waitForExistence(timeout: 5))
        XCTAssertTrue(message("退回来的 UAT 短信", "未送达").exists)
        XCTAssertFalse(message("退回来的 UAT 短信", "未送达 · 轻点重试").exists)

        // Only this app has this one. It is taken back, written again, and refused again.
        write("today #fail")
        XCTAssertTrue(message("today #fail", "未送达 · 轻点重试").waitForExistence(timeout: 5))
        capture("unsent-here", app: app)
        // The keyboard comes back after the message was typed for the test, and moves it.
        let bubble = app.staticTexts["today #fail"].firstMatch
        var place = CGRect.null
        while place != bubble.frame { place = bubble.frame; try await Task.sleep(nanoseconds: 700_000_000) }
        bubble.press(forDuration: 1)
        XCTAssertTrue(app.buttons["重新发送"].waitForExistence(timeout: 3) && app.buttons["复制短信"].exists)
        app.buttons["编辑"].tap()
        let typed = app.descendants(matching: .any).matching(NSPredicate(format: "value == %@", "today #fail")).firstMatch
        XCTAssertTrue(typed.waitForExistence(timeout: 3), "It is back in the composer")
        XCTAssertFalse(message("today #fail", "未送达 · 轻点重试").exists)
        app.buttons["发送"].tap()
        XCTAssertTrue(message("today #fail", "未送达 · 轻点重试").waitForExistence(timeout: 5))
        if !sideBySide(app) { backButton(app).tap() }
        says(row, "未送达", "today #fail")
        section(app, "home").tap()
        says(recent, "未送达", "today #fail")
        XCTAssertLessThan(recent.frame.minY, app.buttons["activity-message-uat-line-a:UAT-SERVICE"].frame.minY, "Written last, so it comes first")
        capture("unsent-recents-here", app: app)

        // The app remembers it until it is deleted, also after this test.
        recent.tap()
        let refused = message("today #fail", "未送达 · 轻点重试")
        XCTAssertTrue(refused.waitForExistence(timeout: 6))
        app.staticTexts["today #fail"].firstMatch.press(forDuration: 1)
        XCTAssertTrue(app.buttons["删除"].waitForExistence(timeout: 3))
        app.buttons["删除"].tap()
        XCTAssertTrue(refused.waitForNonExistence(timeout: 5))
        if !sideBySide(app) { backButton(app).tap() }
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertFalse(recent.label.contains("未送达"), recent.label)
    }

    /// A number as people write it at home is saved; one that is refused says why beside it, above the keyboard.
    func testNewContactTakesANumberWithoutItsCountryCode() async throws {
        let app = try await launch()
        section(app, "contacts").tap()
        app.buttons["新建联系人"].tap()
        let name = app.textFields["姓名"], number = app.textFields["电话号码"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["地区代码"].value as? String, "US", "The region starts as the country of the default line")
        name.tap()
        name.typeText("Neighbour")
        number.tap()
        number.typeText("202555")
        closeNumberPad(app)
        app.buttons["保存"].tap()

        let refusal = app.staticTexts["这个号码不对，请检查位数和地区。"]
        XCTAssertTrue(refusal.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertGreaterThanOrEqual(refusal.frame.minY, number.frame.minY, "It stands beneath the number")
        XCTAssertLessThan(refusal.frame.maxY, app.keyboards.firstMatch.frame.minY, "The keyboard does not cover it")
        capture("contact-number-refused", app: app)

        number.tap()
        number.typeText("0177")
        XCTAssertFalse(refusal.exists, "The number is being corrected")
        closeNumberPad(app)
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["Neighbour"].waitForExistence(timeout: 5))
        XCTAssertFalse(name.exists)
        capture("contact-saved-without-country-code", app: app)

        // Chosen in the dialer, from the list or by typing the name, the number has its country for any SIM.
        app.buttons["拨号"].firstMatch.tap()
        let entry = app.textFields["dial-number"]
        XCTAssertTrue(app.buttons["选择联系人"].waitForExistence(timeout: 5))
        app.buttons["选择联系人"].tap()
        let saved = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "2025550177")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        saved.tap()
        XCTAssertTrue(app.buttons["dial-delete"].waitForExistence(timeout: 5))
        XCTAssertEqual(entry.value as? String, "+12025550177")
        XCTAssertTrue(app.staticTexts["Neighbour"].exists, "It says who will be called")
        app.buttons["dial-delete"].press(forDuration: 4)
        app.buttons["dial-keyboard-toggle"].tap()
        entry.typeText("Neigh")
        let suggestion = app.buttons["dial-suggestion"].firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 5))
        // The system keyboard pushes the dialer up, and a tap meanwhile lands beside the suggestion.
        var place = CGRect.zero
        while place != suggestion.frame {
            place = suggestion.frame
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        suggestion.tap()
        XCTAssertTrue(app.buttons["dial-key-1"].waitForExistence(timeout: 5), "The keypad is back to place the call")
        let filled = NSPredicate { _, _ in entry.value as? String == "+12025550177" }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: filled, object: nil)], timeout: 5)
        capture("dialer-number-with-country", app: app)

        // Entered as it was saved, it is still the person whose name shows who gets the message.
        app.buttons["dial-delete"].press(forDuration: 4)
        for key in "2025550177" { app.buttons["dial-key-\(key)"].tap() }
        XCTAssertTrue(app.staticTexts["Neighbour"].waitForExistence(timeout: 5))
        app.buttons["发短信"].firstMatch.tap()
        XCTAssertTrue(app.textViews["短信内容"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["+12025550177"].exists)
        capture("dialer-writes-with-country", app: app)
    }

    /// A sender saved as a contact is written to from the dialer in the conversation that is there, not on an empty page.
    func testDialerWritesInTheConversationThatIsThere() async throws {
        let app = try await launch(configuration: ["savedSender": true])
        app.buttons["拨号"].firstMatch.tap()
        XCTAssertTrue(app.buttons["dial-key-1"].waitForExistence(timeout: 5))
        for key in "10690000005" { app.buttons["dial-key-\(key)"].tap() }
        XCTAssertTrue(app.staticTexts["示例银行"].waitForExistence(timeout: 5))
        app.buttons["发短信"].firstMatch.tap()
        let received = NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "收到", "您的卡已寄出")
        XCTAssertTrue(app.descendants(matching: .any).matching(received).firstMatch.waitForExistence(timeout: 5))
        capture("dialer-conversation-of-a-sender", app: app)
    }

    /// A number without a country code is one of the country of the card, also while the line is in another.
    func testNumberSaysWhichCountryItGoesTo() async throws {
        let app = try await launch(configuration: ["contactWithTwoNumbers": true])
        let own = app.staticTexts["美国 +1"], local = app.staticTexts["日本 +81"], change = app.buttons["改成日本 +81"]
        app.buttons["拨号"].firstMatch.tap()
        XCTAssertTrue(app.buttons["dial-key-0"].waitForExistence(timeout: 5))
        for key in "09012345678" { app.buttons["dial-key-\(key)"].tap() }
        XCTAssertTrue(own.waitForExistence(timeout: 5))
        capture("dialer-country-of-the-card", app: app)
        change.tap()
        XCTAssertTrue(local.waitForExistence(timeout: 5))
        XCTAssertFalse(own.exists || change.exists)
        XCTAssertEqual(app.textFields["电话号码或联系人姓名"].value as? String, "+819012345678")
        // Another number is another question, and of a short one there is nothing to say.
        app.buttons["删除一位"].press(forDuration: 4)
        for key in "10086" { app.buttons["dial-key-\(key)"].tap() }
        XCTAssertTrue(local.waitForNonExistence(timeout: 3))
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(own.exists)
        // Somebody who may be meant is offered, but the digits are still what is dialed.
        app.buttons["删除一位"].press(forDuration: 2)
        for key in "2025550107" { app.buttons["dial-key-\(key)"].tap() }
        XCTAssertTrue(own.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["dial-suggestion"].exists)
        capture("dialer-country-below-a-contact", app: app)
        app.buttons["收起拨号盘"].tap()

        section(app, "messages").tap()
        XCTAssertTrue(app.buttons["新建短信"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["新建短信"].firstMatch.tap()
        let recipient = app.textFields["姓名或号码"]
        XCTAssertTrue(recipient.waitForExistence(timeout: 5))
        recipient.tap()
        recipient.typeText("090-1234-5678")
        XCTAssertTrue(own.waitForExistence(timeout: 5))
        capture("message-country-of-the-card", app: app)
        change.tap()
        XCTAssertTrue(local.waitForExistence(timeout: 5))
        XCTAssertFalse(own.exists || change.exists)
        XCTAssertEqual(recipient.value as? String, "+819012345678")
    }

    /// iPadOS floats a number pad over a phone number field, and the first tap beside the pad only closes it.
    private func closeNumberPad(_ app: XCUIApplication) {
        let beside = app.otherElements["PopoverDismissRegion"].firstMatch
        guard beside.waitForExistence(timeout: UIDevice.current.userInterfaceIdiom == .pad ? 2 : 0) else { return }
        beside.tap()
        XCTAssertTrue(beside.waitForNonExistence(timeout: 3))
    }

    func testContactBatchDeleteKeepsItsOriginalSelection() async throws {
        let app = try await launch(configuration: ["secondContact": true, "contactDeleteDelayMS": 8000])
        section(app, "contacts").tap()
        let original = app.buttons["contact-uat-contact-example"]
        let other = app.buttons["contact-uat-contact-second"]
        XCTAssertTrue(original.waitForExistence(timeout: 6))
        original.press(forDuration: 0.65)
        XCTAssertTrue(app.staticTexts["已选择 1 项"].waitForExistence(timeout: 3))
        app.buttons["删除"].tap()
        app.alerts.buttons["删除"].tap()
        var started = false
        for _ in 0..<12 where !started {
            let state = try await fixture("/__uat/state")
            started = (state["operations"] as? [[String: Any]] ?? []).contains { $0["phase"] as? String == "started" }
            if !started { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(started)
        XCTAssertFalse(original.isEnabled)
        XCTAssertFalse(other.isEnabled, "Selection must be frozen during the submitted deletion")
        // Selection replaces the tab bar with its toolbar, so a tab switch cannot interrupt it.
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertFalse(section(app, "settings").exists, "Selection must hide the tab bar")
        }
        let gone = NSPredicate(format: "exists == false")
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: gone, object: original)], timeout: 12)
        XCTAssertTrue(other.exists)
        let state = try await fixture("/__uat/state")
        XCTAssertEqual((state["contacts"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }, ["uat-contact-second"])
        capture("fixed-contact-delete-selection", app: app)
    }

    func testHomeSwipeCancelAndSharedReadState() async throws {
        let app = try await launch()
        let row = app.buttons["activity-message-\(threadID)"]
        capture("home-portrait", app: app)
        row.swipeLeft()
        app.buttons["删除"].firstMatch.tap()
        XCTAssertTrue(app.alerts["确认删除？"].waitForExistence(timeout: 3))
        app.alerts.buttons["取消"].tap()
        XCTAssertTrue(row.exists, "Cancelling deletion must leave the row in place")
        row.swipeRight()
        XCTAssertTrue(app.buttons["标为已读"].waitForExistence(timeout: 3))
        app.buttons["标为已读"].tap()
        let read = NSPredicate(format: "value CONTAINS %@", "已读")
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: read, object: row)], timeout: 8)
        section(app, "messages").tap()
        let messageRow = app.buttons["message-\(threadID)"]
        XCTAssertTrue(messageRow.waitForExistence(timeout: 5))
        XCTAssertTrue((messageRow.value as? String)?.contains("已读") == true)
        capture("messages-shared-read-state", app: app)
        let state = try await fixture("/__uat/state")
        let threads = state["threads"] as? [[String: Any]] ?? []
        XCTAssertEqual(threads.first?["unread_count"] as? Int, 0)
    }

    func testHomeQuickViewKeepsContextActionsAndModuleSelection() async throws {
        let app = try await launch()
        XCTAssertEqual(app.textFields.count, 0, "Home is a quick view, not a search workspace")
        for label in ["选择活动", "筛选线路", "仅收藏", "全部", "未读"] {
            XCTAssertFalse(app.buttons[label].exists, "Home must not show the management toolbar")
        }
        capture("home-quick-view", app: app)
        let message = app.buttons["activity-message-\(threadID)"]
        message.press(forDuration: 1)
        XCTAssertTrue(app.buttons["复制号码"].waitForExistence(timeout: 3))
        app.buttons["取消收藏"].tap()
        let notFavorite = NSPredicate(format: "NOT (value CONTAINS %@)", "已收藏")
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: notFavorite, object: message)], timeout: 5)
        section(app, "messages").tap()
        let messageRow = app.buttons["message-\(threadID)"]
        XCTAssertTrue(messageRow.waitForExistence(timeout: 5))
        XCTAssertTrue(app.searchFields.firstMatch.exists, "Search remains available in Messages")
        XCTAssertFalse((messageRow.value as? String)?.contains("已收藏") == true)
        messageRow.press(forDuration: 0.65)
        XCTAssertTrue(app.staticTexts["已选择 1 项"].waitForExistence(timeout: 3))
        app.buttons["message-uat-line-a:UAT-SERVICE"].tap()
        XCTAssertTrue(app.staticTexts["已选择 2 项"].exists)
        XCTAssertTrue(app.buttons["标为已读"].exists, "Mixed read state defaults to Mark Read")
        capture("messages-batch-selection", app: app)
        app.buttons["收藏"].tap()
        let favorite = NSPredicate(format: "value CONTAINS %@", "已收藏")
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: favorite, object: messageRow)], timeout: 8)
        app.buttons["完成"].tap()
        section(app, "home").tap()
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertTrue((message.value as? String)?.contains("已收藏") == true)
        XCTAssertEqual(app.textFields.count, 0)
    }

    func testMessageConversationStartsAtUnreadAndAcknowledgesSnapshot() async throws {
        let app = try await launch(configuration: ["firstUnreadMessageID": 8])
        section(app, "messages").tap()
        let row = app.buttons["message-\(threadID)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.staticTexts["未读短信"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["未读短信"].isHittable, "The first unread marker must be visible without scrolling")
        XCTAssertTrue(app.staticTexts["历史 UAT 消息 8"].isHittable)
        // The conversation scrolls under the translucent navigation bar; measure from its edge.
        XCTAssertLessThan(app.staticTexts["未读短信"].frame.minY - app.navigationBars.firstMatch.frame.maxY, 40,
                          "The unread target must be aligned near the top of the conversation")
        capture("message-unread-anchor-and-day-groups", app: app)

        let conversation = app.scrollViews.firstMatch
        let dragStart = conversation.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        let dragEnd = conversation.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.5))
        dragStart.press(
            forDuration: 0.05,
            thenDragTo: dragEnd,
            withVelocity: .slow,
            thenHoldForDuration: 0.5
        )

        var readOperation: [String: Any]?
        for _ in 0..<20 where readOperation == nil {
            let state = try await fixture("/__uat/state")
            let operations = state["operations"] as? [[String: Any]] ?? []
            readOperation = operations.last {
                $0["pathname"] as? String == "/api/v1/messages/read"
            }
            if readOperation == nil { try await Task.sleep(nanoseconds: 250_000_000) }
        }
        XCTAssertEqual(readOperation?["through_message_id"] as? Int, 30)
    }

    /// At the end of a conversation, new messages come into view. Whoever reads further up stays there, and what came in
    /// does not count as read before it is in sight.
    func testNewMessageLeavesWhoReadsFurtherUpInPlace() async throws {
        let app = try await launch(configuration: ["messagesRead": true])
        section(app, "messages").tap()
        app.buttons["message-\(threadID)"].tap()
        let conversation = app.scrollViews.firstMatch, below = app.buttons["新短信"]
        func receive(_ text: String) async throws -> XCUIElement {
            _ = try await fixture("/__uat/receive", body: ["thread_key": threadID, "content": text])
            return app.staticTexts[text]
        }
        func reads() async throws -> Int {
            let operations = (try await fixture("/__uat/state"))["operations"] as? [[String: Any]] ?? []
            return operations.filter { $0["pathname"] as? String == "/api/v1/messages/read" }.count
        }
        XCTAssertTrue(app.staticTexts["第 3 条未读 UAT 消息。"].waitForExistence(timeout: 6))
        let followed = try await receive("一条 UAT 短信")
        XCTAssertTrue(followed.waitForExistence(timeout: 6) && followed.isHittable)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        var seen = try await reads()
        XCTAssertEqual(seen, 1)

        func drag(from start: CGFloat, to end: CGFloat) {
            conversation.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: start))
                .press(forDuration: 0.05, thenDragTo: conversation.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: end)))
        }
        drag(from: 0.2, to: 0.9)
        drag(from: 0.7, to: 0.4)
        XCTAssertFalse(followed.isHittable, "The end must be out of sight")
        // How far a drag carries on is never the same.
        let history = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "历史 UAT 消息 "))
        let reading = app.staticTexts[try XCTUnwrap(history.allElementsBoundByIndex.first(where: \.isHittable)).label], place = reading.frame
        let unseen = try await receive("又一条 UAT 短信")
        XCTAssertTrue(below.waitForExistence(timeout: 6))
        XCTAssertEqual(reading.frame.minY, place.minY, accuracy: 1)
        capture("message-while-reading-up", app: app)
        seen = try await reads()
        XCTAssertEqual(seen, 1, "Nobody has seen the second one yet")

        below.tap()
        XCTAssertTrue(unseen.waitForExistence(timeout: 4))
        XCTAssertTrue(below.waitForNonExistence(timeout: 4))
        seen = try await reads()
        XCTAssertEqual(seen, 2)
    }

    /// What is typed is looked for in every message, not only in the last one of each conversation. A result opens its
    /// conversation at that message, without counting the new ones further down as read, and is still there afterwards.
    func testSearchFindsWhatWasSaidLongAgo() async throws {
        let app = try await launch(configuration: ["longConversation": 300])
        defer { XCUIDevice.shared.orientation = .portrait }
        if UIDevice.current.userInterfaceIdiom == .pad { await rotate(app, to: .landscapeLeft) }
        section(app, "messages").tap()
        let field = app.searchFields.firstMatch, found = app.buttons["found-1022"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("停水")
        XCTAssertTrue(found.waitForExistence(timeout: 8))
        XCTAssertTrue(found.label.contains("点停水，请提前储水"), found.label)
        XCTAssertFalse(app.staticTexts["对话"].exists, "Nobody is called that")
        capture("search-found", app: app)

        found.tap()
        let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "停水，请提前储水")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 8) && message.isHittable)
        XCTAssertEqual(message.frame.midY, app.frame.midY, accuracy: app.frame.height / 5, "The conversation opens at the message")
        capture("search-opened", app: app)
        func reads() async throws -> Int {
            let operations = (try await fixture("/__uat/state"))["operations"] as? [[String: Any]] ?? []
            return operations.filter { $0["pathname"] as? String == "/api/v1/messages/read" }.count
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        var seen = try await reads()
        XCTAssertEqual(seen, 0, "Nobody has seen the new messages yet")
        let place = message.frame
        _ = try await fixture("/__uat/receive", body: ["thread_key": "uat-line-a:+12025550150", "content": "刚到的 UAT 短信"])
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(message.frame.minY, place.minY, accuracy: 1, "Reading goes on where it was")

        app.buttons["新短信"].tap()
        XCTAssertTrue(app.staticTexts["刚到的 UAT 短信"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["新短信"].waitForNonExistence(timeout: 5))
        seen = try await reads()
        XCTAssertEqual(seen, 1)
        if !sideBySide(app) { backButton(app).tap() }
        XCTAssertTrue(found.waitForExistence(timeout: 5) && found.isHittable)
        XCTAssertEqual(field.value as? String, "停水")

        // Unread is what a conversation is, not a message.
        app.buttons["未读"].firstMatch.tap()
        XCTAssertTrue(found.waitForNonExistence(timeout: 3))
        app.buttons["全部"].firstMatch.tap()
        XCTAssertTrue(found.waitForExistence(timeout: 5))
    }

    /// The phone may only have the end of a conversation. If the rest does not come, the page says so instead of showing
    /// something else than what was looked for.
    func testFoundMessageThatDoesNotLoadSaysSo() async throws {
        let app = try await launch(configuration: ["longConversation": 300])
        section(app, "messages").tap()
        let conversation = app.buttons["message-uat-line-a:+12025550150"], newest = app.staticTexts["长对话第 300 条"]
        XCTAssertTrue(conversation.waitForExistence(timeout: 5))
        conversation.tap()
        XCTAssertTrue(newest.waitForExistence(timeout: 8))
        backButton(app).tap()
        let field = app.searchFields.firstMatch, found = app.buttons["found-1022"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("停水")
        XCTAssertTrue(found.waitForExistence(timeout: 8))
        _ = try await fixture("/__uat/connectivity", body: ["online": false])
        found.tap()
        XCTAssertTrue(app.staticTexts["暂时无法载入"].waitForExistence(timeout: 20))
        XCTAssertFalse(newest.exists, "The end of the conversation is not what was looked for")
        capture("found-not-loaded", app: app)
        _ = try await fixture("/__uat/connectivity", body: ["online": true])
        app.buttons.matching(NSPredicate(format: "label == %@", "重试")).allElementsBoundByIndex.last?.tap()
        let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "停水，请提前储水")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 20) && message.isHittable)
    }

    /// People come first, then what was written. No answer is not the same as nothing found.
    func testSearchShowsPeopleAndMessagesApart() async throws {
        let app = try await launch()
        section(app, "messages").tap()
        let field = app.searchFields.firstMatch, conversation = app.buttons["message-\(threadID)"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("shili")
        XCTAssertTrue(app.staticTexts["短信里没有这几个字"].waitForExistence(timeout: 8))
        XCTAssertTrue(conversation.exists, "Found by the pinyin of the name")
        XCTAssertTrue(app.staticTexts["对话"].exists)
        capture("search-people", app: app)

        _ = try await fixture("/__uat/connectivity", body: ["online": false])
        field.typeText("x")
        XCTAssertTrue(app.staticTexts["没能查找短信"].waitForExistence(timeout: 8))
        capture("search-failed", app: app)
        _ = try await fixture("/__uat/connectivity", body: ["online": true])
        app.collectionViews.buttons["重试"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["没有匹配结果"].waitForExistence(timeout: 8))
        capture("search-nothing", app: app)

        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "uat")
        let last = app.buttons["found-31"]
        XCTAssertTrue(last.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["message-uat-line-a:UAT-SERVICE"].exists)
        XCTAssertLessThan(app.buttons["message-uat-line-a:UAT-SERVICE"].frame.minY, last.frame.minY)
        capture("search-both", app: app)
    }

    /// When a message came can be read without a swipe, with the hours that the system uses.
    func testConversationSaysWhenMessagesCame() async throws {
        for (region, times) in [("zh_CN", ["今天 09:05", "12:33"]), ("en_US", ["今天 上午9:05", "中午12:33"])] {
            let app = try await launch(configuration: ["messagesToday": true], arguments: ["-AppleLocale", region])
            section(app, "messages").tap()
            app.buttons["message-\(threadID)"].tap()
            let received = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "482913")).element(boundBy: sideBySide(app) ? 1 : 0)
            XCTAssertTrue(received.waitForExistence(timeout: 6))
            let headings = app.staticTexts.matching(identifier: "message-heading").allElementsBoundByIndex
            XCTAssertEqual(headings.suffix(2).map(\.label), times, "At first, and again after a pause; not at 09:20, right after the first")
            XCTAssertLessThan(headings.last!.frame.midY, received.frame.minY)
            capture("message-times-\(region)", app: app)
        }
    }

    /// Below a message with a code, a button copies the code and nothing else of it. The menu of the message begins with the same.
    func testCodeIsCopiedAlone() async throws {
        let app = try await launch(configuration: ["messagesToday": true], arguments: ["-AppleLanguages", "(zh-Hans)"])
        section(app, "messages").tap()
        app.buttons["message-\(threadID)"].tap()
        let copy = app.buttons["复制验证码 482913"], composer = app.textViews["短信内容"]
        XCTAssertTrue(copy.waitForExistence(timeout: 6))
        XCTAssertGreaterThanOrEqual(copy.frame.height, 44)
        capture("code", app: app)
        copy.tap()
        XCTAssertTrue(app.buttons["已复制"].waitForExistence(timeout: 2))
        XCTAssertTrue(copy.waitForExistence(timeout: 4), "It can be copied again")

        composer.tap()
        composer.press(forDuration: 1)
        XCTAssertTrue(app.menuItems["粘贴"].waitForExistence(timeout: 4))
        app.menuItems["粘贴"].tap()
        let pasted = app.descendants(matching: .any).matching(NSPredicate(format: "value == %@", "482913")).firstMatch
        XCTAssertTrue(pasted.waitForExistence(timeout: 4))
        capture("code-pasted", app: app)

        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "验证码 482913，")).firstMatch.press(forDuration: 1)
        let whole = app.buttons["复制短信"]
        XCTAssertTrue(whole.waitForExistence(timeout: 3))
        XCTAssertLessThan(copy.firstMatch.frame.minY, whole.frame.minY)
        capture("code-menu", app: app)
    }

    /// A tap on a web address first says to which domain it leads. The words around it stay as they were.
    func testWebAddressSaysWhereItLeads() async throws {
        let app = try await launch(configuration: ["webAddress": true])
        section(app, "messages").tap()
        app.buttons["message-\(threadID)"].tap()
        let received = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "详情见 example.com/notice")).firstMatch
        let sent = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "我发你 www.example.org")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 6))
        capture("web-addresses", app: app)

        received.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 36, dy: 23)).tap()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 1), "This is no address")
        received.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 110, dy: 23)).tap()
        let asks = app.alerts["example.com"]
        XCTAssertTrue(asks.waitForExistence(timeout: 3))
        XCTAssertTrue(asks.staticTexts["http://example.com/notice"].exists)
        XCTAssertTrue(asks.buttons["打开"].exists && asks.buttons["复制链接"].exists)
        capture("web-address-asks", app: app)
        asks.buttons["取消"].tap()
        XCTAssertTrue(asks.waitForNonExistence(timeout: 3))

        sent.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0)).withOffset(CGVector(dx: -60, dy: 23)).tap()
        XCTAssertTrue(app.alerts["www.example.org"].waitForExistence(timeout: 3))
    }

    func testMessageSwipeBackAfterSwitchingTabs() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = try await launch()
        section(app, "messages").tap()
        let row = app.buttons["message-\(threadID)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let back = backButton(app)
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        let conversation = app.scrollViews.firstMatch
        let leftStart = conversation.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.45))
        let leftEnd = conversation.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.45))
        leftStart.press(forDuration: 0.05, thenDragTo: leftEnd)
        XCTAssertTrue(back.exists, "Timestamp reveal must keep the conversation open")

        let contentStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.45))
        let contentEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.45))
        let cancelledEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.45))
        let restingBackX = back.frame.minX
        contentStart.press(forDuration: 0.05, thenDragTo: cancelledEnd, withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(back.exists, "Cancelling an interactive swipe must retain the conversation")
        let settled = NSPredicate { _, _ in abs(back.frame.minX - restingBackX) < 1 }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: settled, object: back)], timeout: 3)
        // A quick swipe: a drag that stops before it lifts springs back at times, also in system apps.
        contentStart.press(forDuration: 0, thenDragTo: contentEnd, withVelocity: 1_500, thenHoldForDuration: 0)
        let gone = NSPredicate(format: "exists == false")
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: gone, object: back)], timeout: 5)
        guard !back.exists else { return }
        XCTAssertTrue(row.isHittable, "Right swipe must return to the message list")

        // A conversation hides the tab bar, so the retained tab is re-entered from the list
        // before the conversation is opened again.
        section(app, "home").tap()
        section(app, "messages").tap()
        row.tap()
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertFalse(section(app, "home").exists, "A conversation owns the bottom edge")
        let edgeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
        edgeStart.press(forDuration: 0, thenDragTo: contentEnd, withVelocity: 1_500, thenHoldForDuration: 0)
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: gone, object: back)], timeout: 5)
        XCTAssertTrue(row.isHittable, "Edge back must survive a retained tab disappearing and reappearing")
        capture("messages-swipe-back-and-tab-reentry", app: app)
    }

    func testCachedConversationKeepsItsInitialPositionDuringRefresh() async throws {
        let app = try await launch(configuration: ["messagesRead": true])
        section(app, "messages").tap()
        let row = app.buttons["message-\(threadID)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.exists)
        let listFrame = search.frame
        row.tap()
        let latest = app.staticTexts["第 3 条未读 UAT 消息。"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertTrue(latest.isHittable, "A read conversation must initially show its latest message")
        if sideBySide(app) {
            section(app, "home").tap()
            section(app, "messages").tap()
        } else {
            backButton(app).tap()
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertEqual(search.frame.minY, listFrame.minY, accuracy: 1)
        }
        _ = try await fixture("/__uat/configure", body: ["messageReadDelayMS": 4000])
        let state = try await fixture("/__uat/state")
        let before = state["messageReadsCompleted"] as? Int ?? 0
        if sideBySide(app) {
            section(app, "home").tap()
            section(app, "messages").tap()
        } else {
            row.tap()
        }
        XCTAssertTrue(latest.waitForExistence(timeout: 2))
        XCTAssertTrue(latest.isHittable, "Cached history must open at the same target before the request finishes")
        let initialFrame = latest.frame
        let pending = try await fixture("/__uat/state")
        XCTAssertEqual(pending["messageReadsCompleted"] as? Int, before, "Capture must precede the delayed response")
        var refreshed = false
        for _ in 0..<50 where !refreshed {
            let state = try await fixture("/__uat/state")
            refreshed = (state["messageReadsCompleted"] as? Int ?? 0) > before
            if !refreshed { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(refreshed)
        XCTAssertTrue(latest.isHittable)
        XCTAssertEqual(latest.frame.minY, initialFrame.minY, accuracy: 1, "Refreshing the same history must not move the viewport")
        capture("messages-stable-cached-position", app: app)
        let earliest = app.staticTexts["历史 UAT 回复 1"]
        for _ in 0..<5 where !earliest.isHittable {
            app.scrollViews.firstMatch.swipeDown()
        }
        XCTAssertTrue(earliest.isHittable, "The timestamp gesture must leave vertical history scrolling available")
    }

    func testHomeCallRecordingAndNavigation() async throws {
        let app = try await launch()
        app.buttons["activity-call-uat-call-example"].tap()
        XCTAssertTrue(app.staticTexts["录音片段 1"].waitForExistence(timeout: 5))
        capture("home-call-recording-detail", app: app)
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertEqual(app.buttons["activity-message-\(threadID)"].exists, sideBySide(app))
            XCUIDevice.shared.orientation = .landscapeLeft
            let landscape = NSPredicate { _, _ in app.frame.width > app.frame.height }
            await fulfillment(of: [XCTNSPredicateExpectation(predicate: landscape, object: app)], timeout: 5)
            XCTAssertTrue(app.staticTexts["录音片段 1"].waitForExistence(timeout: 3))
            // Let the system rotation snapshot finish before retaining visual evidence.
            try await Task.sleep(nanoseconds: 800_000_000)
            capture("ipad-landscape-master-detail", app: app)
            XCUIDevice.shared.orientation = .portrait
        } else {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
            let finish = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: finish)
            XCTAssertTrue(app.buttons["activity-message-\(threadID)"].waitForExistence(timeout: 4))
        }
    }

    func testDirectMessageShowsLineAndReusesExistingThread() async throws {
        var app = try await launch()
        section(app, "calls").tap()
        XCTAssertTrue(app.buttons["call-uat-call-missed"].waitForExistence(timeout: 5))
        app.buttons["call-uat-call-missed"].tap()
        let message = contentButton(app, "短信")
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.tap()
        XCTAssertTrue(app.staticTexts["发送线路"].waitForExistence(timeout: 5), "A new peer shows the sending line")
        capture("direct-message-new-peer", app: app)

        // Until its first message is sent, only this app has the conversation. It is listed all the same.
        let composer = app.textViews["短信内容"], unsent = app.staticTexts["first #fail"].firstMatch
        composer.tap()
        composer.typeText("first #fail")
        app.buttons["发送"].tap()
        XCTAssertTrue(unsent.waitForExistence(timeout: 5))
        backButton(app).tap()
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        section(app, "messages").tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'message-' AND label CONTAINS %@", "未送达, first #fail")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        capture("direct-message-listed", app: app)
        row.tap()
        XCTAssertTrue(unsent.waitForExistence(timeout: 5))
        unsent.press(forDuration: 1)
        XCTAssertTrue(app.buttons["删除"].waitForExistence(timeout: 3))
        app.buttons["删除"].tap()
        XCTAssertTrue(unsent.waitForNonExistence(timeout: 5))
        if !sideBySide(app) { backButton(app).tap() }
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))

        // Once a message is sent, the page becomes the conversation, and the next one is typed without a tap.
        section(app, "calls").tap()
        message.tap()
        composer.tap()
        composer.typeText("first #fail")
        app.buttons["发送"].tap()
        XCTAssertTrue(unsent.waitForExistence(timeout: 5))
        composer.typeText("second")
        app.buttons["发送"].tap()
        XCTAssertTrue(app.staticTexts["发送线路"].waitForNonExistence(timeout: 5))
        app.typeText("third")
        let typed = app.descendants(matching: .any).matching(NSPredicate(format: "value == %@", "third")).firstMatch
        XCTAssertTrue(typed.waitForExistence(timeout: 5))
        capture("direct-message-goes-on", app: app)

        // Deleted, the conversation takes along what was never sent in it.
        backButton(app).tap()
        section(app, "messages").tap()
        let sent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'message-' AND label CONTAINS %@", "second")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        sent.swipeLeft()
        app.buttons["删除"].firstMatch.tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertTrue(sent.waitForNonExistence(timeout: 5))
        XCTAssertFalse(row.waitForExistence(timeout: 2), "It must not come back as one that only this app has")

        app = try await launch()
        section(app, "contacts").tap()
        XCTAssertTrue(app.buttons["contact-uat-contact-example"].waitForExistence(timeout: 5))
        app.buttons["contact-uat-contact-example"].tap()
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.tap()
        let history = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "UAT 消息")).firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 5), "An existing thread opens its conversation")
        XCTAssertFalse(app.staticTexts["发送线路"].exists)
        capture("direct-message-existing-thread", app: app)
    }

    func testCallStartFailureOutsideDialerIsPresented() async throws {
        addUIInterruptionMonitor(withDescription: "Microphone permission") { alert in
            let deny = alert.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Don")).firstMatch
            guard deny.exists else { return false }
            deny.tap()
            return true
        }
        let app = try await launch()
        section(app, "contacts").tap()
        XCTAssertTrue(app.buttons["contact-uat-contact-example"].waitForExistence(timeout: 5))
        app.buttons["contact-uat-contact-example"].tap()
        let call = contentButton(app, "呼叫")
        XCTAssertTrue(call.waitForExistence(timeout: 5))
        call.tap()
        // Interact once so a pending system permission prompt reaches the monitor.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        app.swipeUp()
        XCTAssertTrue(app.alerts["无法发起通话"].waitForExistence(timeout: 10))
        capture("call-start-failure-alert", app: app)
        app.alerts["无法发起通话"].buttons["好"].tap()
        XCTAssertFalse(app.alerts["无法发起通话"].waitForExistence(timeout: 2))
    }

    func testCallBatchDeleteRequiresConfirmationAndUpdatesHome() async throws {
        let app = try await launch()
        section(app, "calls").tap()
        let call = app.buttons["call-uat-call-example"]
        let missed = app.buttons["call-uat-call-missed"]
        XCTAssertTrue(call.waitForExistence(timeout: 5))
        call.press(forDuration: 0.65)
        XCTAssertTrue(app.staticTexts["已选择 1 项"].waitForExistence(timeout: 3))
        missed.tap()
        app.buttons["删除"].tap()
        let confirmation = app.alerts["删除所选通话？"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 3))
        confirmation.buttons["取消"].tap()
        XCTAssertTrue(call.exists && missed.exists)
        let before = try await fixture("/__uat/state")
        XCTAssertEqual((before["operations"] as? [Any])?.count, 0)
        app.buttons["删除"].tap()
        confirmation.buttons["删除"].tap()
        let removed = NSPredicate(format: "exists == false")
        await fulfillment(of: [
            XCTNSPredicateExpectation(predicate: removed, object: missed),
            XCTNSPredicateExpectation(predicate: removed, object: call)
        ], timeout: 8)
        section(app, "home").tap()
        XCTAssertTrue(app.buttons["activity-message-\(threadID)"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["activity-call-uat-call-example"].exists)
        XCTAssertFalse(app.buttons["activity-call-uat-call-missed"].exists)
        section(app, "calls").tap()
        app.buttons["有录音"].tap()
        XCTAssertFalse(app.buttons["call-uat-call-example"].exists)
        let after = try await fixture("/__uat/state")
        XCTAssertEqual((after["threads"] as? [Any])?.count, 2)
        XCTAssertEqual((after["calls"] as? [[String: Any]])?.map { $0["id"] as? String }, ["uat-call-screened"])
        XCTAssertEqual((after["recordings"] as? [Any])?.count, 0)
        XCTAssertEqual((after["operations"] as? [Any])?.count, 1)
    }

    func testRemovedDetailAfterResumeRemainsNavigable() async throws {
        let app = try await launch()
        app.buttons["activity-call-uat-call-example"].tap()
        XCTAssertTrue(app.staticTexts["录音片段 1"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "Only an app that has left can come back")
        _ = try await fixture("/api/v1/calls/batch", body: ["action": "delete", "ids": ["uat-call-example"]], method: "PATCH")
        app.activate()
        if sideBySide(app) {
            XCTAssertTrue(app.staticTexts["选择短信或通话"].waitForExistence(timeout: 8))
        } else {
            XCTAssertTrue(app.staticTexts["条目已不可用"].waitForExistence(timeout: 8))
            backButton(app).tap()
        }
        XCTAssertTrue(app.buttons["activity-message-\(threadID)"].exists)
        XCTAssertFalse(app.buttons["activity-call-uat-call-example"].exists)
    }

    func testOfflineHistoryAndAutomaticReconnect() async throws {
        let app = try await launch()
        app.terminate()
        _ = try await fixture("/__uat/connectivity", body: ["online": false])
        app.launch()
        XCTAssertTrue(app.otherElements["connection-offline"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["activity-message-\(threadID)"].exists, "Cached history must remain available")
        XCTAssertTrue(app.staticTexts["待同步"].exists, "Cached line status must not claim to be live")
        capture("offline-history", app: app)
        _ = try await fixture("/__uat/connectivity", body: ["online": true])
        let recovered = NSPredicate(format: "exists == false")
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: recovered, object: app.otherElements["connection-offline"])], timeout: 40)
        XCTAssertTrue(app.buttons["activity-message-\(threadID)"].exists)
        let state = try await fixture("/__uat/state")
        XCTAssertEqual((state["operations"] as? [Any])?.count, 0, "Reconnect must never replay writes")
        capture("automatically-reconnected", app: app)
    }
}
