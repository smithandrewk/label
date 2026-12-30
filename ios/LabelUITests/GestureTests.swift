import Network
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
        let all = try await get("/api/recordings") as! [[String: Any]]
        guard all.allSatisfy({ $0["dataset"] as? String == "demo" }) else { throw XCTSkip("not a demo server") }
        for r in all {      // start clean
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

    private func open(via: String? = nil) async throws {
        let id = try await today()
        app.launchArguments = ["-server", via ?? server, "-place.\(id)", "\(8.2 * 3600 * 25) 30", "-timing", "YES"]
        app.launch()
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recording:' AND label BEGINSWITH 'Today'")).firstMatch.tap()
        XCTAssert(app.buttons["chip:walking"].waitForExistence(timeout: 10))
        try await Task.sleep(for: .seconds(1))
        // a label a failed test started is still going: that is how it should be, but not here
        let left = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Do not mark'"))
        while left.count > 0 { left.firstMatch.tap() }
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

    func testHoldAndSlide() async throws {
        try await open()
        app.buttons["chip:walking"].tap(); slide(-100); app.buttons["chip:walking"].tap()
        let e = try await saved("marked") { $0.count == 1 }[0]
        let f = clip("walking").frame
        at(f.midX, f.midY).press(forDuration: 0.6, thenDragTo: at(f.midX + 63, f.midY), withVelocity: 100, thenHoldForDuration: 0.3)
        let m = try await saved("slid") { $0.first?["start_ns"] as? Int != e["start_ns"] as? Int }[0]
        XCTAssertGreaterThan(m["start_ns"] as! Int, e["start_ns"] as! Int)
        XCTAssertEqual((m["end_ns"] as! Int) - (m["start_ns"] as! Int), (e["end_ns"] as! Int) - (e["start_ns"] as! Int), "as long as before")
        app.buttons["Label"].tap(); shot("06-relabel"); app.buttons["chip:smoking"].tap()
        _ = try await saved("relabeled") { $0.first?["label"] as? String == "smoking" }
    }

    /// The phone loses the server, a label is made, the app is closed, and the label still gets there. Once.
    func testOffline() async throws {
        let line = try await Line(to: server)
        try await open(via: "http://127.0.0.1:\(line.port)")
        app.buttons["chip:walking"].tap()
        line.cut = true
        slide(-120)
        app.buttons["chip:walking"].tap()
        XCTAssert(app.descendants(matching: .any)["state"].firstMatch.waitForExistence(timeout: 20))
        clip("walking").tap()
        slide(60); app.buttons["End here"].tap()
        try await Task.sleep(for: .seconds(1)); shot("40-offline")
        let none = try await mine(today())
        XCTAssertEqual(none.count, 0)
        app.terminate()
        app.launch()
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'kept on this phone'")).firstMatch.waitForExistence(timeout: 10))
        try await Task.sleep(for: .seconds(1)); shot("41-offline-list")
        line.cut = false
        let e = try await saved("sent later") { $0.first?["version"] as? Int == 2 }
        XCTAssertEqual(e.count, 1)
        XCTAssertLessThan(Double((e[0]["end_ns"] as! Int) - (e[0]["start_ns"] as! Int)) / 1e9, 110)
    }

    func testAppSwitcherSeesNoSignal() async throws {
        try await open()
        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .seconds(4))
        app.activate()
        try await Task.sleep(for: .seconds(1)); shot("50-back")
        XCTAssert(app.buttons["chip:walking"].exists)
    }

    func testNewLabel() async throws {
        try await open()
        let name = "test \(Int.random(in: 1000...9999))", other = name + " b"
        app.buttons["New label"].tap()
        app.textFields.firstMatch.typeText(name)
        app.buttons["Start it"].tap()
        let chip = app.buttons["chip:" + name]
        XCTAssert(chip.waitForExistence(timeout: 3))
        for _ in 0..<8 { XCTAssert(chip.exists, "stays once it is sent"); try await Task.sleep(for: .milliseconds(250)) }
        shot("60-new-label")
        slide(-80); chip.tap()
        _ = try await saved("with the new label") { $0.count == 1 && $0[0]["label"] as? String == name }

        clip(name).tap(); app.buttons["Label"].tap()
        try await Task.sleep(for: .seconds(1)); shot("61-relabel")
        app.buttons["New label"].tap()
        app.textFields.firstMatch.typeText(other)
        app.buttons["Use it"].tap()
        _ = try await saved("changed to another new one") { $0.count == 1 && $0[0]["label"] as? String == other }
    }

    func testAStartedLabelSurvivesClosingTheApp() async throws {
        try await open()
        app.buttons["chip:eating"].tap()
        app.terminate(); app.launch()
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recording:' AND label BEGINSWITH 'Today'")).firstMatch.tap()
        XCTAssert(app.buttons["Do not mark eating"].waitForExistence(timeout: 10))
        try await Task.sleep(for: .seconds(1)); shot("51-still-going")
        slide(-90)
        app.buttons["chip:eating"].tap()
        _ = try await saved("ended") { $0.count == 1 && $0[0]["label"] as? String == "eating" }
    }

    /// Keeps the signal moving at three zooms; what each frame costs is in the log.
    func testMoving() async throws {
        try await open()
        let el = app.descendants(matching: .any)["signal"].firstMatch
        for zoom in [1, 5, 0.03] {
            if zoom != 1 { el.pinch(withScale: zoom, velocity: zoom > 1 ? 4 : -4) }
            for i in 0..<6 { slide(i % 2 == 0 ? 250 : -250, speed: 1200) }
        }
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

/// A wire between the app and the server that can be cut.
private final class Line: @unchecked Sendable {
    private let listener: NWListener, queue = DispatchQueue(label: "line"), target: NWEndpoint
    private var open: [NWConnection] = []
    var port: UInt16 { listener.port!.rawValue }
    var cut = false { didSet { queue.sync { if cut { open.forEach { $0.cancel() }; open = [] } } } }

    init(to server: String) async throws {
        let u = URL(string: server)!
        target = .hostPort(host: .init(u.host()!), port: .init(rawValue: UInt16(u.port!))!)
        listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { [weak self] a in
            guard let self else { return }
            if cut { return a.cancel() }
            let b = NWConnection(to: target, using: .tcp)
            open += [a, b]
            for c in [a, b] { c.start(queue: queue) }
            pass(a, b); pass(b, a)
        }
        listener.start(queue: queue)
        while listener.port == nil || listener.port == 0 { try await Task.sleep(for: .milliseconds(20)) }
    }
    private func pass(_ a: NWConnection, _ b: NWConnection) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, error in
            if let d, !d.isEmpty { b.send(content: d, completion: .contentProcessed { _ in }) }
            if done || error != nil { a.cancel(); b.cancel() } else { self.pass(a, b) }
        }
    }
}
