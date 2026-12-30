import Foundation

/// Tiles of one recording's min and max pyramid, in memory only. Level 0 holds samples, (m, c) floats;
/// a level above it holds bins, (m, c, 2).
@MainActor
final class Tiles {
    static let fanout = 8
    struct Key: Hashable { var level: Int; var index: Int }
    typealias Fetch = (Key, String) async throws -> Data

    let size: Int
    let channels: Int
    private(set) var n: Int
    private(set) var levels: Int
    private var rev: Int
    private(set) var bins: [Int] = []

    private var cache: [Key: ContiguousArray<Float>] = [:]
    private var used: [Key: Int] = [:]
    private var clock = 0
    private var bytes = 0
    private let limit: Int
    private var stale: Set<Key> = []            // shown until the new one is here
    private var flying: Set<Key> = []
    private var queue: [Key] = []               // the last one goes first
    private var retry: [Key: Date] = [:]
    private var closed = false
    private let fetch: Fetch
    var onLoad: () -> Void = {}
    /// Goes up whenever a tile comes in or the recording changes, so drawings made from tiles know they are old.
    private(set) var generation = 0
    /// Goes up when samples that were here already may look different: a tile came in for the second time.
    private(set) var epoch = 0

    init(n: Int, channels: Int, levels: Int, size: Int, rev: Int, limit: Int = 96 << 20, fetch: @escaping Fetch) {
        self.n = n; self.channels = channels; self.levels = levels; self.size = size; self.rev = rev
        self.limit = limit; self.fetch = fetch
        count()
    }

    static func span(_ level: Int) -> Int { 1 << (3 * level) }

    private func count() { bins = (0..<levels).map { (n + Self.span($0) - 1) / Self.span($0) } }

    private func full(_ k: Key) -> Bool { (k.index + 1) * size * Self.span(k.level) <= n }

    /// The recording got longer, or (rev) holes in it were filled.
    func grow(n: Int, levels: Int, rev: Int) {
        for k in Set(cache.keys).union(flying) where rev != self.rev || !full(k) { stale.insert(k) }
        self.n = n; self.levels = levels; self.rev = rev
        count()
        generation += 1
    }

    func peek(_ k: Key) -> ContiguousArray<Float>? { cache[k] }

    /// Ask for a tile unless it is here. What is asked for last is fetched first.
    func want(_ k: Key) {
        guard !closed, k.level >= 0, k.level < levels, k.index >= 0, k.index * size < bins[k.level] else { return }
        clock += 1
        used[k] = clock
        if (cache[k] != nil && !stale.contains(k)) || flying.contains(k) { return }
        if let at = retry[k], at > .now { return }
        if queue.last != k {
            queue.removeAll { $0 == k }
            queue.append(k)
        }
        pump()
    }

    /// Forget requests that nobody waits for any more.
    func keep(_ on: (Key) -> Bool) { queue.removeAll { !on($0) } }

    func close() { closed = true; queue = []; cache = [:] }

    private func pump() {
        while flying.count < 6, let k = queue.popLast() {
            flying.insert(k)
            stale.remove(k)                     // set again if the recording grows while this is on its way
            var q: [String] = []
            if !full(k) { q.append("n=\(n)") }
            if rev > 0 { q.append("rev=\(rev)") }
            let query = q.isEmpty ? "" : "?" + q.joined(separator: "&")
            Task {
                do {
                    let data = try await fetch(k, query)
                    guard !closed else { return }
                    store(k, data)
                } catch {
                    if cache[k] != nil { stale.insert(k) }
                    retry[k] = .now + 2
                    Task { try? await Task.sleep(for: .seconds(2.1)); onLoad() }
                }
                flying.remove(k)
                pump()
            }
        }
    }

    private func store(_ k: Key, _ data: Data) {
        let a = data.withUnsafeBytes { ContiguousArray($0.bindMemory(to: Float.self)) }
        bytes += (a.count - (cache[k]?.count ?? 0)) * 4
        if cache.updateValue(a, forKey: k) != nil { epoch += 1 }
        retry[k] = nil
        generation += 1
        if bytes > limit { trim(to: limit * 3 / 4) }
        onLoad()
    }

    /// Drop what was not looked at for longest, never the coarsest levels: the strip on top needs them.
    func trim(to goal: Int) {
        for k in cache.keys.filter({ $0.level < levels - 2 }).sorted(by: { used[$0, default: 0] < used[$1, default: 0] }) {
            if bytes <= goal { break }
            bytes -= cache.removeValue(forKey: k)!.count * 4
            used[k] = nil
            stale.remove(k)
        }
        generation += 1
    }

    /// Everything from the top down that fits in `most` tiles, so there is always something to show.
    func preload(most: Int = 48) {
        var ks: [Key] = [], left = most
        for l in stride(from: levels - 1, through: 0, by: -1) {
            let m = (bins[l] + size - 1) / size
            if m > left { break }
            left -= m
            ks += (0..<m).map { Key(level: l, index: $0) }
        }
        for k in ks.reversed() { want(k) }
    }
}
