import XCTest

/// Fingers on the real app, against a Label server with demo data (never a real one: these tests make and delete labels).
///
///     uv run python scripts/demo.py --data /tmp/demo && uv run label --data /tmp/demo serve --port 8571
///     uv run python scripts/demo_feed.py --server http://127.0.0.1:8571
///
/// LABEL_TEST_SERVER in Signing.xcconfig says where it is. With LABEL_TEST_SHOTS, pictures are saved in that folder.
@MainActor
final class GestureTests: XCTestCase {
    private var app: XCUIApplication!
    private var server: String { "http://" + (ProcessInfo.processInfo.environment["LABEL_TEST_SERVER"].flatMap { $0.isEmpty ? nil : $0 } ?? "127.0.0.1:8571") }

    override func setUp() async throws {
        continueAfterFailure = false
        for r in try await get("/api/recordings") as! [[String: Any]] {     // start clean: only demo recordings
            guard r["dataset"] as? String == "demo" else { throw XCTSkip("not a demo server") }
            for e in try await mine(r["id"] as! String) { try await post("/api/events/\(e["id"]!)/delete", ["version": e["version"]!]) }
        }
        for l in ["walking", "eating"] { try await post("/api/labels", ["dataset": "demo", "name": l]) }
        app = XCUIApplication()
    }

    // MARK: the server, seen from outside the app

    private func get(_ path: String) async throws -> Any {
        let (d, _) = try await URLSession.shared.data(from: URL(string: server + path)!)
        return try JSONSerialization.jsonObject(with: d)
    }
    @discardableResult
    private func post(_ path: String, _ body: [String: Any], method: String = "POST") async throws -> Int {
        var r = URLRequest(url: URL(string: server + path)!)
        r.httpMethod = method
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return (try await URLSession.shared.data(for: r).1 as! HTTPURLResponse).statusCode
    }
    private func mine(_ rec: String) async throws -> [[String: Any]] {
        let r = try await get("/api/recordings/\(rec)") as! [String: Any]
        return (r["events"] as! [[String: Any]]).filter { $0["source"] as? String == r["user"] as? String }
    }
    /// My labels in today's recording, once `ok` holds. Saving takes a moment.
    private func saved(_ what: String, _ ok: ([[String: Any]]) -> Bool) async throws -> [[String: Any]] {
        var got: [[String: Any]] = []
        for _ in 0..<40 {
            got = try await mine(today())
            if ok(got) { return got }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTFail("\(what): the server has \(got)")
        return got
    }
    private var todayID: String?
    private func today() async throws -> String {
        if let todayID { return todayID }
        let r = (try await get("/api/recordings") as! [[String: Any]]).filter { $0["feed"] as? String == "open" }.max { ($0["start_ns"] as! Int) < ($1["start_ns"] as! Int) }
        todayID = r?["id"] as? String
        return try XCTUnwrap(todayID, "run scripts/demo_feed.py first")
    }

    // MARK: the app

    private func open(_ extra: [String] = [], wait: Bool = true) async throws {
        let id = try await today()
        app.launchArguments = ["-server", server, "-place.\(id)", "\(8.2 * 3600 * 25) 30"] + extra
        app.launch()
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recording:' AND label BEGINSWITH 'Today'")).firstMatch.tap()
        if wait { XCTAssert(app.buttons["chip:walking"].waitForExistence(timeout: 10)) }
        try await Task.sleep(for: .seconds(1))
    }
    private var canvas: XCUICoordinate { app.windows.firstMatch.coordinate(withNormalizedOffset: .zero) }
    private var signal: CGRect { app.otherElements["signal"].exists ? app.otherElements["signal"].frame : app.descendants(matching: .any)["signal"].firstMatch.frame }
    private func at(_ x: Double, _ y: Double) -> XCUICoordinate { canvas.withOffset(CGVector(dx: x, dy: y)) }
    private func slide(_ dx: Double, speed: XCUIGestureVelocity = 300) {
        let s = signal
        at(s.midX - dx / 2, s.midY).press(forDuration: 0.02, thenDragTo: at(s.midX + dx / 2, s.midY), withVelocity: speed, thenHoldForDuration: 0.15)
    }
    private func clip(_ label: String) -> XCUIElement { app.descendants(matching: .any)["mine:" + label].firstMatch }
    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["LABEL_TEST_SHOTS"], !dir.isEmpty else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(filePath: dir).appending(path: name + ".png"))
    }

    // MARK: tests

    func testMarkPullSplitDeleteUndo() async throws {
        try await open()
        shot("01-open")
        let before = app.buttons["time"].label
        app.buttons["chip:walking"].tap()
        slide(-160)
        XCTAssertNotEqual(app.buttons["time"].label, before, "the signal moved")
        shot("02-marking")
        app.buttons["chip:walking"].tap()
        var e = try await saved("marked") { $0.count == 1 }
        let start = e[0]["start_ns"] as! Int, end = e[0]["end_ns"] as! Int
        XCTAssertEqual(Double(end - start) / 1e9, 160 * 30 / 25, accuracy: 30)

        // select it and pull its end by the handle
        clip("walking").tap()
        XCTAssert(app.buttons["Split"].waitForExistence(timeout: 3))
        shot("03-selected")
        let f = clip("walking").frame
        at(f.maxX + 11, f.midY).press(forDuration: 0.05, thenDragTo: at(f.maxX + 71, f.midY), withVelocity: 120, thenHoldForDuration: 0.3)
        e = try await saved("pulled") { $0.first?["end_ns"] as? Int != end }
        XCTAssertEqual(e[0]["start_ns"] as! Int, start)
        XCTAssertEqual(Double(e[0]["end_ns"] as! Int - end) / 1e9, 60 * 30 / 25, accuracy: 15)
        shot("04-pulled")
        let pulled = e[0]["end_ns"] as! Int

        slide(40)
        app.buttons["Split"].tap()
        e = try await saved("split") { $0.count == 2 }
        XCTAssertEqual(Set(e.map { $0["start_ns"] as! Int }).intersection(e.map { $0["end_ns"] as! Int }).count, 1, "the halves touch")
        XCTAssertEqual(e.map { $0["end_ns"] as! Int }.max(), pulled)
        shot("05-split")
        app.buttons["Delete"].tap()
        _ = try await saved("deleted") { $0.count == 1 }
        app.buttons["Undo"].tap(); app.buttons["Undo"].tap(); app.buttons["Undo"].tap()
        e = try await saved("undone") { $0.count == 1 && $0[0]["end_ns"] as? Int == end }
        XCTAssertEqual(e[0]["start_ns"] as! Int, start)
        app.buttons["Redo"].tap()
        _ = try await saved("redone") { $0.count == 1 && $0[0]["end_ns"] as? Int == pulled }
    }

    func testZoomAndLook() async throws {
        try await open()
        let el = app.descendants(matching: .any)["signal"].firstMatch
        el.pinch(withScale: 4, velocity: 3)
        try await Task.sleep(for: .seconds(1)); shot("10-pinched-in")
        let s = signal
        for i in 0..<4 { at(s.midX, s.midY).doubleTap(); try await Task.sleep(for: .seconds(0.8)); if i == 3 { shot("11-samples") } }
        el.pinch(withScale: 0.1, velocity: -4); el.pinch(withScale: 0.05, velocity: -4); el.pinch(withScale: 0.05, velocity: -4)
        try await Task.sleep(for: .seconds(1)); shot("12-pinched-out")
        // the strip: early in the day, where there are averages and a hole
        at(s.width * 0.12, s.minY - 50).tap()
        try await Task.sleep(for: .seconds(1)); shot("13-strip")
        at(s.width * 0.8, s.midY).press(forDuration: 0.01, thenDragTo: at(s.width * 0.3, s.midY), withVelocity: 2500, thenHoldForDuration: 0); shot("14-flung")
        app.buttons["View"].tap(); app.buttons["Show all of it"].tap()
        try await Task.sleep(for: .seconds(1)); shot("16-whole-day")
        XCUIDevice.shared.orientation = .landscapeLeft
        try await Task.sleep(for: .seconds(1.5)); shot("15-landscape")
        XCUIDevice.shared.orientation = .portrait
    }

    func testReadOnlyLayerIsCopiedNotChanged() async throws {
        try await open()
        let sleep = app.descendants(matching: .any)["sensor:charging"].firstMatch
        let s = signal
        for _ in 0..<2 { app.descendants(matching: .any)["signal"].firstMatch.pinch(withScale: 0.3, velocity: -3) }
        XCTAssert(sleep.waitForExistence(timeout: 3))
        at(max(sleep.frame.minX, s.minX) + 10, sleep.frame.midY).tap()
        XCTAssert(app.buttons["Copy to mine"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Delete"].exists)
        shot("20-read-only")
        app.buttons["Copy to mine"].tap()
        let e = try await saved("copied") { $0.count == 1 }
        XCTAssertEqual(e[0]["label"] as! String, "charging")
        XCTAssert(app.buttons["Delete"].waitForExistence(timeout: 3))
        shot("21-copied")
    }

    func testSomebodyElseChangedIt() async throws {
        try await open()
        app.buttons["chip:eating"].tap(); slide(-120); app.buttons["chip:eating"].tap()
        let e = try await saved("marked") { $0.count == 1 }[0]
        let code = try await post("/api/events/\(e["id"]!)", ["version": e["version"]!, "end_ns": (e["end_ns"] as! Int) + 40_000_000_000], method: "PATCH")
        XCTAssertEqual(code, 200)
        clip("eating").tap()
        app.buttons["Start here"].exists ? () : XCTFail("tools")
        slide(50)
        app.buttons["End here"].tap()
        XCTAssert(app.staticTexts["“eating” was changed somewhere else"].waitForExistence(timeout: 5))
        shot("30-conflict")
        let now = try await mine(today())
        XCTAssertEqual(now.count, 1)
        XCTAssertEqual(now[0]["end_ns"] as! Int, (e["end_ns"] as! Int) + 40_000_000_000, "theirs is untouched")
        app.buttons["Add mine next to it"].tap()
        _ = try await saved("both") { $0.count == 2 }
        shot("31-both")
    }
}
