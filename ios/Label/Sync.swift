import Foundation
import Network
import Observation
import UIKit

/// Keeps every edit on the phone until the server has it, and sends them one after the other.
@MainActor @Observable
final class Sync {
    private(set) var ledger = Ledger()
    /// The last thing we heard from the server was an answer.
    private(set) var reachable = true
    /// The file with the edits could not be written. Said out loud, because closing the app would lose them.
    private(set) var unkept = false

    @ObservationIgnored let server: any EventAPI
    @ObservationIgnored private let file: URL?
    @ObservationIgnored private var sending: Task<Void, Never>?
    @ObservationIgnored private var onItsWay: String?            // the recording an edit is being sent for
    @ObservationIgnored private var changes: [String: Int] = [:]  // by recording: an answer from before a change is old
    @ObservationIgnored private var again: Task<Void, Never>?
    @ObservationIgnored private var tries = 0
    @ObservationIgnored private var paths: NWPathMonitor?
    /// Set while a finger is on an event, so it does not change under it.
    @ObservationIgnored var held = false

    init(_ server: any EventAPI, file: URL?) {
        self.server = server
        self.file = file
        if let file, let data = try? Data(contentsOf: file) {
            if let k = try? JSONDecoder().decode(Ledger.Kept.self, from: data) {
                ledger.kept = k
            } else {        // never write over edits we cannot read
                try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date.now.timeIntervalSince1970))"))
            }
        }
    }

    convenience init(_ server: Server) {
        var dir = URL.applicationSupportDirectory.appending(path: "edits")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? dir.setResourceValues(v)
        let name = "\(server.base.host() ?? "")-\(server.base.port ?? 0)".replacing(/[^A-Za-z0-9.-]/, with: "_")
        self.init(server, file: dir.appending(path: name + ".json"))
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] p in
            if p.status == .satisfied { Task { @MainActor in self?.kick() } }
        }
        m.start(queue: .main)
        paths = m
        kick()
    }

    /// The person moved on to another server. What is waiting stays in its file.
    func stop() { stopped = true; paths?.cancel(); again?.cancel(); sending?.cancel() }
    @ObservationIgnored private var stopped = false

    var waiting: Int { ledger.kept.queue.count }

    /// Change the ledger, keep it, and send what is new.
    func edit(_ f: (inout Ledger) -> Void) {
        f(&ledger)
        changes[ledger.rec, default: 0] += 1
        keep()
        kick()
    }

    private func keep() {
        guard let file else { return }
        do {
            try JSONEncoder().encode(ledger.kept).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            unkept = false
        } catch { unkept = true }
    }

    // MARK: reading

    /// The recording as it is now. Its events go into the ledger, unless something was changed here in the
    /// meantime: then the answer may be older than the change, and nil says to ask again later.
    func load(_ id: String) async throws -> Recording? {
        if onItsWay == id { return nil }
        let before = changes[id, default: 0]
        let r: Recording
        do { r = try await server.recording(id) } catch {
            if case Failure.unreachable = error { reachable = false }
            throw error
        }
        if !reachable { reachable = true; tries = 0 }
        kick()
        guard before == changes[id, default: 0], onItsWay != id, !held else { return nil }
        ledger.load(rec: id, user: r.user, r.events)
        return r
    }

    // MARK: sending

    func kick() {
        again?.cancel(); again = nil
        guard !stopped, sending == nil, ledger.next != nil else { return }
        // a few more seconds if the app is put away in the middle of it
        let bg = UIApplication.shared.beginBackgroundTask(withName: "edits")
        sending = Task {
            await drain()
            sending = nil
            UIApplication.shared.endBackgroundTask(bg)
        }
    }

    private func drain() async {
        while let e = ledger.next, !Task.isCancelled {
            onItsWay = e.rec
            defer { onItsWay = nil }
            do {
                if e.unsure && e.kind == .create {
                    // It may have arrived, and sending it again would make a second one. Look first.
                    let r = try await server.recording(e.rec)
                    if ledger.arrived(in: r.events, user: r.user) { sent(e); continue }
                }
                ledger.sending()
                keep()
                switch e.kind {
                case .create: ledger.done(try await server.create(e.rec, e.state))
                case .update: ledger.done(try await server.update(e.serverID ?? e.key, version: e.version ?? 0, e.state))
                case .delete: ledger.done(try await server.delete(e.serverID ?? e.key, version: e.version ?? 0))
                case .restore: ledger.done(try await server.restore(e.serverID ?? e.key, version: e.version ?? 0))
                case .addLabel: _ = try await server.addLabel(e.dataset, e.state.label); ledger.done(nil)
                }
            } catch Failure.conflict(let now) {
                ledger.conflict(now)
            } catch Failure.refused(let why) {
                ledger.refused(why)
            } catch {
                reachable = false
                tries += 1
                let wait = min(30, pow(2, Double(tries)))
                again = Task { try? await Task.sleep(for: .seconds(wait)); if !Task.isCancelled { kick() } }
                return
            }
            sent(e)
        }
    }

    private func sent(_ e: Edit) {
        reachable = true
        tries = 0
        changes[e.rec, default: 0] += 1
        keep()
    }
}
