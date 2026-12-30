import Foundation
import Observation

/// One recording that is open: what is selected, what is being marked, and every change to a label, with undo.
/// Times are samples while they move and nanoseconds once they are kept.
@MainActor @Observable
final class Labeler {
    enum Phase: Equatable { case opening, open, failed(String) }

    let id: String
    let sync: Sync
    private(set) var phase = Phase.opening
    private(set) var rec: Summary?
    private(set) var user = ""
    private var serverTags: [Tag] = []
    private var added: [String] = []        // made here: sent ones are not in serverTags until the next answer
    @ObservationIgnored private(set) var tiles: Tiles?
    @ObservationIgnored private let server: Server

    private(set) var selection: String?
    /// A short message that goes away by itself.
    private(set) var note: String?
    @ObservationIgnored private var noteTask: Task<Void, Never>?

    private struct Change { var key: String; var before: EventState?; var after: EventState }
    private struct Action { var changes: [Change] = []; var marksBefore: [Mark]; var marksAfter: [Mark] }
    private var done: [Action] = []
    private var undone: [Action] = []

    /// Called when something changed that the canvas shows.
    @ObservationIgnored var onChange: () -> Void = {}

    init(_ id: String, server: Server, sync: Sync) {
        self.id = id; self.server = server; self.sync = sync
    }

    // MARK: opening and growing

    static let lookEvery = 20.0

    /// Opens the recording and keeps looking for what is new until it is put away.
    func run() async {
        while !Task.isCancelled {
            let ok = await look()
            try? await Task.sleep(for: .seconds(!ok && rec == nil ? 2 : ok ? Self.lookEvery : 5))
        }
    }

    /// True when there was a usable answer.
    @discardableResult
    func look() async -> Bool {
        do {
            var r = try await sync.load(id)
            for _ in 0..<20 where r == nil && rec == nil {        // an edit was just being sent
                try await Task.sleep(for: .milliseconds(150))
                r = try await sync.load(id)
            }
            if let r { take(r) }
            return true
        } catch Failure.refused(let why) {
            if rec == nil { phase = .failed(why) }
        } catch {
            if rec == nil, !Task.isCancelled { phase = .failed("No answer from \(server.base.host() ?? "Label"). Is Tailscale on?") }
        }
        return false
    }

    private func take(_ r: Recording) {
        let was = rec
        if let t = tiles {
            if r.summary.n_samples != was?.n_samples || r.summary.rev != was?.rev || r.summary.levels != was?.levels {
                t.grow(n: r.summary.n_samples, levels: r.summary.levels, rev: r.summary.rev ?? 0)
                t.want(.init(level: r.summary.levels - 1, index: 0))
            }
        } else {
            let id = id, server = server
            let t = Tiles(n: r.summary.n_samples, channels: r.summary.channels.count, levels: r.summary.levels, size: r.tile, rev: r.summary.rev ?? 0) {
                try await server.tile(id, $0.level, $0.index, query: $1)
            }
            t.preload()
            tiles = t
        }
        user = r.user
        serverTags = r.labels
        rec = r.summary
        if let s = selection, sync.ledger.events[s]?.state.deleted != false { selection = nil }
        phase = .open
        onChange()
    }

    func close() { tiles?.close(); noteTask?.cancel() }

    // MARK: what there is

    var events: [String: Event] { sync.ledger.events }
    var selected: Event? { selection.flatMap { events[$0] }.flatMap { $0.state.deleted ? nil : $0 } }
    var selectedIsMine: Bool { selected?.source == user }
    var marks: [Mark] { sync.ledger.kept.marks[id] ?? [] }
    var problems: [Problem] { sync.ledger.kept.problems.filter { $0.rec == id } }

    private static let palette = ["#d1495b", "#2e86ab", "#3b8f4f", "#e09f3e", "#7b4ea3", "#1f9e89", "#c4573a", "#5c6ac4"]

    /// Every label, also ones the server has not heard of yet.
    var allTags: [Tag] {
        var tags = serverTags
        let waiting = sync.ledger.kept.queue.filter { $0.dataset == rec?.dataset && $0.kind == .addLabel }.map(\.state.label)
        for name in added + waiting {
            if let i = tags.firstIndex(where: { $0.name == name }) { tags[i].layer_only = 0 }
            else { tags.append(Tag(name: name, color: Self.palette[tags.count % Self.palette.count], ord: tags.count, layer_only: 0)) }
        }
        return tags
    }
    /// The labels to choose from.
    var tags: [Tag] { allTags.filter { $0.layer_only == 0 } }

    func say(_ s: String) {
        note = s
        noteTask?.cancel()
        noteTask = Task { try? await Task.sleep(for: .seconds(3)); if !Task.isCancelled { note = nil } }
    }

    func select(_ key: String?) {
        guard key != selection else { return }
        selection = key
        onChange()
    }

    // MARK: changing

    private func apply(_ a: Action) {
        let dataset = rec?.dataset ?? ""
        sync.edit { l in
            for c in a.changes { l.change(c.key, to: c.after, dataset: dataset) }
            l.kept.marks[id] = a.marksAfter.isEmpty ? nil : a.marksAfter
        }
        if let s = selection, events[s]?.state.deleted != false { selection = nil }
        onChange()
    }

    private func perform(_ changes: [Change], marks after: [Mark]? = nil) {
        let a = Action(changes: changes, marksBefore: marks, marksAfter: after ?? marks)
        done.append(a)
        undone = []
        apply(a)
    }

    private static func gone(_ s: EventState) -> EventState { var s = s; s.deleted = true; return s }

    var canUndo: Bool { !done.isEmpty }
    var canRedo: Bool { !undone.isEmpty }

    func undo() { if let a = step(&done, forward: false) { undone.append(a) } }
    func redo() { if let a = step(&undone, forward: true) { done.append(a) } }

    /// Only when every event is still the way this action left it: undo must not take back what somebody else did.
    private func step(_ from: inout [Action], forward: Bool) -> Action? {
        guard let a = from.popLast() else { return nil }
        let turned = a.changes.map { c in
            Change(key: c.key, before: forward ? c.before ?? Self.gone(c.after) : c.after, after: forward ? c.after : c.before ?? Self.gone(c.after))
        }
        guard turned.allSatisfy({ events[$0.key]?.state == $0.before }) else {
            say("That label was changed somewhere else, so this cannot be \(forward ? "redone" : "undone").")
            return nil
        }
        apply(Action(changes: forward ? turned : turned.reversed(), marksBefore: marks, marksAfter: forward ? a.marksAfter : a.marksBefore))
        return a
    }

    private func change(_ e: Event, _ f: (inout EventState) -> Void) {
        guard e.source == user else { return }
        var s = e.state
        f(&s)
        guard s != e.state, s.end > s.start else { return }
        perform([Change(key: e.key, before: e.state, after: s)])
    }

    private func newKey() -> String { "new-" + UUID().uuidString }

    /// Start a label at the playhead, or end it there if it was started.
    func mark(_ label: String, at sample: Double) {
        guard let rec else { return }
        let at = rec.times.ns(min(max(sample, 0), Double(rec.n_samples)))
        guard let m = marks.first(where: { $0.label == label }) else {
            return perform([], marks: marks + [Mark(label: label, start: at)])
        }
        guard m.start != at else { return say("Move the signal to where \(label) ends, then tap it again.") }
        let s = EventState(label: label, start: min(m.start, at), end: max(m.start, at))
        perform([Change(key: newKey(), before: nil, after: s)], marks: marks.filter { $0 != m })
    }

    func cancelMark(_ label: String) { perform([], marks: marks.filter { $0.label != label }) }

    func set(_ key: String, start: Int, end: Int) {
        if let e = events[key] { change(e) { $0.start = start; $0.end = end } }
    }

    func canSplit(at sample: Double) -> Bool {
        guard let e = selected, let t = rec?.times.ns(sample) else { return false }
        return selectedIsMine && e.state.start < t && t < e.state.end
    }
    func split(at sample: Double) {
        guard canSplit(at: sample), let e = selected, let t = rec?.times.ns(sample) else { return }
        var left = e.state, right = e.state
        left.end = t; right.start = t
        let key = newKey()
        perform([Change(key: e.key, before: e.state, after: left), Change(key: key, before: nil, after: right)])
        selection = key
    }
    func canStart(at sample: Double) -> Bool {
        guard let e = selected, let t = rec?.times.ns(sample) else { return false }
        return selectedIsMine && t < e.state.end && t != e.state.start && t >= 0
    }
    func canEnd(at sample: Double) -> Bool {
        guard let e = selected, let t = rec?.times.ns(sample) else { return false }
        return selectedIsMine && t > e.state.start && t != e.state.end
    }
    func start(at sample: Double) { if canStart(at: sample), let e = selected, let t = rec?.times.ns(sample) { change(e) { $0.start = t } } }
    func end(at sample: Double) { if canEnd(at: sample), let e = selected, let t = rec?.times.ns(sample) { change(e) { $0.end = t } } }
    func relabel(_ label: String) { if let e = selected { change(e) { $0.label = label } } }
    func delete() { if let e = selected, selectedIsMine { perform([Change(key: e.key, before: e.state, after: Self.gone(e.state))]) } }

    /// Copy events of a read only layer into mine.
    func copy(_ list: [Event]) {
        guard !list.isEmpty else { return }
        let new = list.map { Change(key: newKey(), before: nil, after: $0.state) }
        perform(new)
        selection = list.count == 1 ? new[0].key : nil
        say(list.count == 1 ? "Copied. This one is yours to change." : "Copied \(list.count) to your labels.")
    }

    func addTag(_ typed: String) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let rec else { return nil }
        if !tags.contains(where: { $0.name == name }) {
            added.append(name)
            sync.edit { $0.addLabel(name, dataset: rec.dataset) }
        }
        return name
    }

    // MARK: edits the server did not take

    func dismiss(_ p: Problem) { sync.edit { $0.kept.problems.removeAll { $0.id == p.id } } }

    /// Put mine back as a label of its own, next to theirs.
    func keepMine(_ p: Problem) {
        var s = p.mine
        s.deleted = false
        perform([Change(key: newKey(), before: nil, after: s)])
        dismiss(p)
    }

    // MARK: finding the way

    /// The start of the next or previous event, in the layer of what is selected or in mine.
    func neighbor(of sample: Double, forward: Bool) -> Event? {
        guard let t = rec?.times.ns(sample) else { return nil }
        let layer = selected?.source ?? user
        let all = events.values.filter { !$0.state.deleted && $0.source == layer }.sorted { ($0.state.start, $0.key) < ($1.state.start, $1.key) }
        if let s = selected, let i = all.firstIndex(where: { $0.key == s.key }) {
            return all.indices.contains(i + (forward ? 1 : -1)) ? all[i + (forward ? 1 : -1)] : nil
        }
        return forward ? all.first { $0.state.start > t } : all.last { $0.state.start < t }
    }
}
