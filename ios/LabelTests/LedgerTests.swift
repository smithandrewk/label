import XCTest
@testable import LabelPhone

/// The queue of edits: nothing lost, nothing twice, nobody overwritten.
final class LedgerTests: XCTestCase {
    private func server(_ id: String, _ start: Int, _ end: Int, v: Int = 1, label: String = "walking", source: String = "me", deleted: Bool = false) -> ServerEvent {
        ServerEvent(id: id, recording_id: "r", source: source, label: label, start_ns: start, end_ns: end, note: nil, version: v, deleted: deleted)
    }
    private func state(_ a: Int, _ b: Int, deleted: Bool = false) -> EventState { EventState(label: "walking", start: a, end: b, deleted: deleted) }
    private func opened(_ list: [ServerEvent] = []) -> Ledger { var l = Ledger(); l.load(rec: "r", user: "me", list); return l }

    func testEditsMadeOfflineCarryTheVersionTheyWereMadeAgainst() {
        var l = opened([server("a", 0, 10, v: 4)])
        l.change("a", to: state(0, 20), dataset: "d")
        l.change("a", to: state(0, 30), dataset: "d")
        XCTAssertEqual(l.kept.queue.map(\.version), [4, nil])
        // the server moved on in the meantime: what is asked for must not become "whatever is there now"
        l.load(rec: "r", user: "me", [server("a", 5, 10, v: 7)])
        XCTAssertEqual(l.kept.queue[0].version, 4)
        XCTAssertEqual(l.events["a"]?.state, state(0, 30), "mine is on screen until the server decides")
        l.sending(); l.conflict(server("a", 5, 10, v: 7))
        XCTAssertTrue(l.kept.queue.isEmpty)
        XCTAssertEqual(l.events["a"]?.state, state(5, 10))
        XCTAssertEqual(l.kept.problems.map(\.mine), [state(0, 30)], "and mine is kept to be read")
        XCTAssertEqual(l.kept.problems[0].theirs, state(5, 10))
    }

    func testEachEditBuildsOnTheOneBefore() {
        var l = opened()
        l.change("new-1", to: state(0, 10), dataset: "d")
        l.change("new-1", to: state(0, 20), dataset: "d")
        l.change("new-1", to: state(0, 20, deleted: true), dataset: "d")
        XCTAssertEqual(l.kept.queue.map(\.kind), [.create, .update, .delete])
        l.sending(); l.done(server("a", 0, 10))
        XCTAssertEqual(l.next?.serverID, "a"); XCTAssertEqual(l.next?.version, 1)
        l.sending(); l.done(server("a", 0, 20, v: 2))
        XCTAssertEqual(l.next?.version, 2)
        l.sending(); l.done(server("a", 0, 20, v: 3, deleted: true))
        XCTAssertNil(l.next)
        // undo of the delete: the same event comes back
        l.change("new-1", to: state(0, 20), dataset: "d")
        XCTAssertEqual(l.next?.kind, .restore); XCTAssertEqual(l.next?.serverID, "a"); XCTAssertEqual(l.next?.version, 3)
    }

    func testRestoreAndChangeInOne() {
        var l = opened([server("a", 0, 10)])
        l.change("a", to: state(0, 10, deleted: true), dataset: "d")
        l.sending(); l.done(server("a", 0, 10, v: 2, deleted: true))
        l.change("a", to: state(0, 50), dataset: "d")
        XCTAssertEqual(l.kept.queue.map(\.kind), [.restore, .update])
        XCTAssertEqual(l.kept.queue.map(\.version), [2, nil])
    }

    func testALostAnswerIsNotAConflict() {
        var l = opened([server("a", 0, 10)])
        l.change("a", to: state(0, 20), dataset: "d")
        l.sending()             // it arrived, the answer did not; sent again it no longer fits
        l.conflict(server("a", 0, 20, v: 2))
        XCTAssertTrue(l.kept.problems.isEmpty)
        XCTAssertEqual(l.events["a"]?.version, 2)
    }

    func testANewLabelWhoseAnswerWasLostIsNotMadeTwice() {
        var l = opened([server("z", 0, 10)])
        l.change("new-1", to: state(0, 10), dataset: "d")
        l.sending()
        XCTAssertFalse(l.arrived(in: [server("z", 0, 10)], user: "me"), "z was there before, so this is not it")
        XCTAssertFalse(l.arrived(in: [server("a", 0, 10, source: "sensor")], user: "me"))
        XCTAssertTrue(l.arrived(in: [server("z", 0, 10), server("a", 0, 10)], user: "me"))
        XCTAssertNil(l.next)
        XCTAssertEqual(l.events["new-1"]?.serverID, "a")
    }

    func testDeletedElsewhereWhileIChangedIt() {
        var l = opened([server("a", 0, 10)])
        l.change("a", to: state(0, 20), dataset: "d")
        l.load(rec: "r", user: "me", [])
        XCTAssertNotNil(l.events["a"], "still there while mine is on its way")
        l.sending(); l.conflict(server("a", 0, 10, v: 2, deleted: true))
        XCTAssertEqual(l.events["a"]?.state.deleted, true)
        XCTAssertNil(l.kept.problems[0].theirs)
    }

    func testRefusedGoesToProblemsAndTheRestGoesOn() {
        var l = opened([server("a", 0, 10), server("b", 0, 10)])
        l.change("a", to: state(0, 999), dataset: "d")
        l.change("b", to: state(0, 20), dataset: "d")
        l.sending(); l.refused("outside the recording")
        XCTAssertEqual(l.events["a"]?.state, state(0, 10))
        XCTAssertEqual(l.kept.problems[0].reason, "outside the recording")
        XCTAssertEqual(l.next?.key, "b")
    }

    func testOtherLayersCannotBeChanged() {
        var l = opened([server("s", 0, 10, source: "sensor")])
        l.change("s", to: state(0, 20), dataset: "d")
        XCTAssertNil(l.next)
    }

    func testTheQueueSurvivesARestart() throws {
        var l = opened([server("a", 0, 10, v: 3)])
        l.change("new-1", to: state(5, 6), dataset: "d")
        l.sending(); l.done(server("b", 5, 6))
        l.change("new-1", to: state(5, 9), dataset: "d")
        l.change("a", to: state(1, 10), dataset: "d")
        var m = Ledger()
        m.kept = try JSONDecoder().decode(Ledger.Kept.self, from: JSONEncoder().encode(l.kept))
        m.load(rec: "r", user: "me", [server("a", 0, 10, v: 3), server("b", 5, 6)])
        XCTAssertEqual(m.events.count, 2)
        XCTAssertEqual(m.events["new-1"]?.state, state(5, 9))
        XCTAssertEqual(m.events["a"]?.state, state(1, 10))
        XCTAssertEqual(m.kept.queue.map(\.version), [1, 3])
    }
}

/// The sender against a server that fails in the ways a phone sees.
@MainActor
final class SyncTests: XCTestCase {
    final class Fake: EventAPI, @unchecked Sendable {
        var events: [String: ServerEvent] = [:], down = false, loseAnswers = 0, calls: [String] = []
        private func answer(_ e: ServerEvent) throws -> ServerEvent {
            events[e.id] = e
            if loseAnswers > 0 { loseAnswers -= 1; throw Failure.unreachable }
            return e
        }
        private func reach(_ s: String) throws { if down { throw Failure.unreachable }; calls.append(s) }
        func recording(_ id: String) async throws -> Recording {
            try reach("get")
            let list = String(data: try JSONEncoder().encode(events.values.filter { !$0.deleted }), encoding: .utf8)!
            return try JSONDecoder().decode(Recording.self, from: Data("""
            {"id":"\(id)","dataset":"d","subject":"s","name":"n","sample_rate_hz":25,"channels":["x"],"n_samples":100,"clock":"wall",
             "start_ns":0,"levels":1,"tile":1024,"labels":[],"user":"me","events":\(list)}
            """.utf8))
        }
        func create(_ rec: String, _ s: EventState) async throws -> ServerEvent {
            try reach("create")
            return try answer(ServerEvent(id: "ev\(events.count)", recording_id: rec, source: "me", label: s.label, start_ns: s.start, end_ns: s.end, note: s.note, version: 1, deleted: false))
        }
        private func change(_ id: String, _ v: Int, _ f: (inout ServerEvent) -> Void) throws -> ServerEvent {
            guard var e = events[id] else { throw Failure.conflict(nil) }
            guard e.version == v else { throw Failure.conflict(e) }
            f(&e); e.version += 1
            return try answer(e)
        }
        func update(_ id: String, version: Int, _ s: EventState) async throws -> ServerEvent { try reach("update"); return try change(id, version) { $0.label = s.label; $0.start_ns = s.start; $0.end_ns = s.end } }
        func delete(_ id: String, version: Int) async throws -> ServerEvent { try reach("delete"); return try change(id, version) { $0.deleted = true } }
        func restore(_ id: String, version: Int) async throws -> ServerEvent { try reach("restore"); return try change(id, version) { $0.deleted = false } }
        func addLabel(_ dataset: String, _ name: String) async throws -> [Tag] { try reach("label"); return [] }
    }
    private func until(_ what: String, _ ok: () -> Bool) async {
        for _ in 0..<300 { if ok() { return }; try? await Task.sleep(for: .milliseconds(20)) }
        XCTFail(what)
    }
    private let s = EventState(label: "walking", start: 0, end: 1_000_000_000)

    func testOfflineEditsAreKeptOnThePhoneAndSentLater() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString), fake = Fake()
        let a = Sync(fake, file: file)
        _ = try await a.load("r")
        fake.down = true
        a.edit { $0.change("new-1", to: self.s, dataset: "d") }
        await until("noticed") { !a.reachable }
        XCTAssertEqual(a.waiting, 1)
        a.stop()
        // the app was closed; the next start finds the edit and sends it
        fake.down = false
        let b = Sync(fake, file: file)
        XCTAssertEqual(b.waiting, 1)
        b.kick()
        await until("sent") { b.waiting == 0 }
        XCTAssertEqual(fake.events.count, 1)
        XCTAssertTrue(b.reachable)
    }

    func testLostAnswersNeitherDoubleNorConflict() async throws {
        let fake = Fake(), a = Sync(fake, file: nil)
        _ = try await a.load("r")
        fake.loseAnswers = 1
        a.edit { $0.change("new-1", to: self.s, dataset: "d") }
        await until("lost") { !a.reachable }
        a.kick()
        await until("settled") { a.waiting == 0 }
        XCTAssertEqual(fake.events.count, 1)
        fake.loseAnswers = 1
        var t = s; t.end = 2_000_000_000
        a.edit { $0.change("new-1", to: t, dataset: "d") }
        await until("lost again") { !a.reachable }
        a.kick()
        await until("settled again") { a.waiting == 0 }
        XCTAssertEqual(fake.events.values.first?.version, 2)
        XCTAssertTrue(a.ledger.kept.problems.isEmpty)
    }

    func testAnUnreadableFileIsPutAsideNotOverwritten() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "edits.json")
        try Data("not json".utf8).write(to: file)
        _ = Sync(Fake(), file: file)
        let left = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(try Data(contentsOf: left[0]), Data("not json".utf8))
    }
}
