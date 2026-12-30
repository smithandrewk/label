import Foundation

/// What a person can change about an event.
struct EventState: Codable, Hashable {
    var label: String
    var start: Int
    var end: Int
    var note: String?
    var deleted = false
}

/// An event on this phone. `key` stays the same from the moment it is made here, also once the
/// server has given it an id, so selection and undo do not lose it.
struct Event: Hashable, Identifiable {
    var key: String
    var serverID: String?
    var source: String
    var state: EventState
    var version: Int
    var id: String { key }
}

/// One change on its way to the server.
struct Edit: Codable, Identifiable {
    enum Kind: String, Codable { case create, update, delete, restore, addLabel }
    var id = UUID()
    var rec: String
    var dataset: String
    var key: String
    var serverID: String?
    var kind: Kind
    /// How the event looks after this change.
    var state: EventState
    /// The version the person was looking at. nil: an earlier edit in the queue decides it.
    var version: Int?
    /// It was sent at least once and no answer came, so it may have arrived.
    var unsure = false
}

/// An edit the server did not take. Kept until it is read, so nothing disappears quietly.
struct Problem: Codable, Identifiable {
    var id = UUID()
    var rec: String
    var dataset: String
    var kind: Edit.Kind
    var mine: EventState
    /// What the server has instead; nil when the event is gone or the server said no for another reason.
    var theirs: EventState?
    var reason: String?
}

/// A label that was started and not ended yet.
struct Mark: Codable, Hashable {
    var label: String
    var start: Int
}

/// The queue of edits and the events of the recording that is open. Pure: no network, no files.
///
/// `base` is what the server is known to have. What is on screen is `base` with the queue played on top.
struct Ledger {
    struct Kept: Codable {
        var queue: [Edit] = []
        var problems: [Problem] = []
        var marks: [String: [Mark]] = [:]      // by recording
    }
    var kept = Kept()
    private(set) var rec = ""
    private(set) var user = ""
    private var base: [String: Event] = [:]
    private(set) var events: [String: Event] = [:]

    // MARK: reading

    /// A fresh answer from the server.
    mutating func load(rec: String, user: String, _ list: [ServerEvent]) {
        if rec != self.rec { base = [:] }
        self.rec = rec
        self.user = user
        let keys = Dictionary(base.values.compactMap { e in e.serverID.map { ($0, e.key) } }, uniquingKeysWith: { a, _ in a })
        // after a restart the queue still knows which key a server id belongs to
        let queued = Dictionary(kept.queue.compactMap { e in e.serverID.map { ($0, e.key) } }, uniquingKeysWith: { a, _ in a })
        var fresh: [String: Event] = [:]
        for s in list where !s.deleted {
            let key = keys[s.id] ?? queued[s.id] ?? s.id
            fresh[key] = Event(key: key, serverID: s.id, source: s.source, state: EventState(s), version: s.version)
        }
        for e in base.values where fresh[e.key] == nil {
            // Undo still needs what was deleted here, and an edit in the queue still needs its event.
            if e.state.deleted || kept.queue.contains(where: { $0.key == e.key }) { fresh[e.key] = e }
        }
        base = fresh
        replay()
    }

    private mutating func replay() {
        events = base
        for e in kept.queue where e.rec == rec && e.kind != .addLabel {
            var ev = events[e.key] ?? Event(key: e.key, serverID: e.serverID, source: user, state: e.state, version: 0)
            ev.state = e.state
            events[e.key] = ev
        }
    }

    // MARK: changing

    /// Bring an event to `to`, whatever that takes. Only ever called for the person's own layer.
    mutating func change(_ key: String, to: EventState, dataset: String) {
        let old = events[key]
        guard old?.state != to, old == nil || old!.source == user else { return }
        let waiting = kept.queue.contains { $0.key == key }
        func edit(_ kind: Edit.Kind, _ s: EventState, first: Bool = true) -> Edit {
            Edit(rec: rec, dataset: dataset, key: key, serverID: old?.serverID, kind: kind, state: s,
                 version: waiting || !first ? nil : old?.version)
        }
        guard let was = old?.state else {
            kept.queue.append(edit(.create, to))
            return replay()
        }
        if to.deleted {
            var gone = was; gone.deleted = true
            kept.queue.append(edit(.delete, gone))
        } else {
            var back = was; back.deleted = false
            if was.deleted { kept.queue.append(edit(.restore, back)) }
            if back != to { kept.queue.append(edit(.update, to, first: !was.deleted)) }
        }
        replay()
    }

    mutating func addLabel(_ name: String, dataset: String) {
        kept.queue.append(Edit(rec: rec, dataset: dataset, key: "label:" + name, kind: .addLabel,
                               state: EventState(label: name, start: 0, end: 0)))
    }

    // MARK: sending

    var next: Edit? { kept.queue.first }

    /// Remember that the first edit is on its way, before it is.
    mutating func sending() { if !kept.queue.isEmpty { kept.queue[0].unsure = true } }

    /// The first edit makes an event and may have arrived. True if it is in this list, and then it is settled.
    mutating func arrived(in list: [ServerEvent], user: String) -> Bool {
        guard let e = kept.queue.first, e.kind == .create else { return false }
        let known = Set(base.values.compactMap(\.serverID) + kept.queue.compactMap(\.serverID))
        guard let s = list.first(where: { !$0.deleted && $0.source == user && !known.contains($0.id) && e.state.same(as: $0) }) else { return false }
        done(s)
        return true
    }

    /// The server took the first edit.
    mutating func done(_ s: ServerEvent?) {
        guard let e = kept.queue.first else { return }
        guard let s else { kept.queue.removeFirst(); return replay() }
        if e.rec == rec { base[e.key] = Event(key: e.key, serverID: s.id, source: s.source, state: EventState(s), version: s.version) }
        settle(at: 0, s)
        replay()
    }

    /// Edit i is on the server as s. The next one for the same event builds on that.
    private mutating func settle(at i: Int, _ s: ServerEvent) {
        let key = kept.queue.remove(at: i).key
        for j in kept.queue.indices where kept.queue[j].key == key { kept.queue[j].serverID = s.id }
        if let j = kept.queue.firstIndex(where: { $0.key == key }) { kept.queue[j].version = s.version }
    }

    /// The version did not fit. Either this very edit arrived earlier and only its answer was lost, or
    /// somebody else changed the event: then theirs stays, and mine is kept aside to be read.
    mutating func conflict(_ now: ServerEvent?) {
        guard let e = kept.queue.first else { return }
        if let now, e.unsure, let v = e.version, now.version == v + 1, e.state.same(as: now) { return done(now) }
        giveUp(theirs: now, reason: nil)
    }

    mutating func refused(_ why: String) { giveUp(theirs: nil, reason: why) }

    private mutating func giveUp(theirs: ServerEvent?, reason: String?) {
        guard let e = kept.queue.first else { return }
        let last = kept.queue.last { $0.key == e.key }!         // what the person had made of it by now
        kept.queue.removeAll { $0.key == e.key }
        kept.problems.append(Problem(rec: e.rec, dataset: e.dataset, kind: last.kind, mine: last.state,
                                     theirs: theirs.flatMap { $0.deleted ? nil : EventState($0) }, reason: reason))
        if e.rec == rec {
            if let t = theirs {
                base[e.key] = Event(key: e.key, serverID: t.id, source: t.source, state: EventState(t), version: t.version)
            } else if reason == nil {
                base[e.key] = nil
            }
        }
        replay()
    }
}

extension EventState {
    init(_ s: ServerEvent) { self.init(label: s.label, start: s.start_ns, end: s.end_ns, note: s.note, deleted: s.deleted) }

    func same(as s: ServerEvent) -> Bool {
        label == s.label && start == s.start_ns && end == s.end_ns && deleted == s.deleted
    }
}
