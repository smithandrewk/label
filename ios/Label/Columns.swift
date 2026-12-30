import Foundation

/// Min and max of every channel for columns that are `width` samples wide. Column j always covers samples
/// [j * width, (j + 1) * width), wherever the view is: moving only shifts the picture, it never makes it shimmer,
/// and a column that was worked out once is kept.
@MainActor
final class Columns {
    enum Kind: UInt8 { case loading, samples, hole, someAverages, averages, outside }

    private(set) var first = 0
    private(set) var count = 0
    private(set) var width = 0.0
    private(set) var lo: ContiguousArray<Float> = []
    private(set) var hi: ContiguousArray<Float> = []
    private(set) var kind: ContiguousArray<Kind> = []
    /// Made from the level that fits, out of bins that are full, so it stays right.
    private var sure: ContiguousArray<Bool> = []
    private var generation = -1
    private var epoch = -1

    static func level(_ width: Double, _ levels: Int) -> Int {
        max(0, min(levels - 1, Int(floor(log2(max(width, 1)) / 3 + 1e-9))))
    }

    func update(_ tiles: Tiles, first f: Int, count m: Int, width w: Double, drawn: Int, level: Int? = nil) {
        let c = tiles.channels, want = level ?? Self.level(w, tiles.levels)
        if w == width, epoch == tiles.epoch, generation == tiles.generation, f == first, m == count { return }
        var lo2 = ContiguousArray<Float>(repeating: .nan, count: m * c), hi2 = lo2
        var kind2 = ContiguousArray<Kind>(repeating: .loading, count: m), sure2 = ContiguousArray(repeating: false, count: m)
        let same = w == width && epoch == tiles.epoch, still = generation == tiles.generation
        for x in 0..<m {
            let o = f + x - first
            if same, o >= 0, o < count, sure[o] || still {
                for ch in 0..<c { lo2[x * c + ch] = lo[o * c + ch]; hi2[x * c + ch] = hi[o * c + ch] }
                kind2[x] = kind[o]; sure2[x] = sure[o]
            } else {
                (kind2[x], sure2[x]) = Self.column(tiles, Double(f + x) * w, Double(f + x + 1) * w, want, drawn, &lo2, &hi2, x * c)
            }
        }
        first = f; count = m; width = w; lo = lo2; hi = hi2; kind = kind2; sure = sure2
        generation = tiles.generation; epoch = tiles.epoch
    }

    private static func column(_ tiles: Tiles, _ s0: Double, _ s1: Double, _ want: Int, _ drawn: Int,
                               _ lo: inout ContiguousArray<Float>, _ hi: inout ContiguousArray<Float>, _ at: Int) -> (Kind, Bool) {
        let c = tiles.channels, size = tiles.size
        if s1 <= 0 { return (.outside, true) }
        if s0 >= Double(tiles.n) { return (.outside, false) }
        for k in want..<tiles.levels {
            let span = Double(Tiles.span(k)), nb = tiles.bins[k]
            let a = Int(floor(s0 / span)), b0 = max(0, a), b1 = min(nb, max(a + 1, Int(ceil(s1 / span))))
            if b0 >= nb || b1 <= b0 { return (.outside, false) }
            var ok = true, b = b0
            while b < b1 {
                let t = b / size, end = min(b1, (t + 1) * size)
                guard let arr = tiles.peek(.init(level: k, index: t)),
                      (end - t * size) * c * (k == 0 ? 1 : 2) <= arr.count else { ok = false; break } // it grew, and the new tile is on its way
                arr.withUnsafeBufferPointer { p in
                    for i in (b - t * size)..<(end - t * size) {
                        for ch in 0..<c {
                            let u = k == 0 ? p[i * c + ch] : p[(i * c + ch) * 2]
                            if u.isNaN { continue }             // a hole
                            let v = k == 0 ? u : p[(i * c + ch) * 2 + 1]
                            if !(lo[at + ch] <= u) { lo[at + ch] = u }
                            if !(hi[at + ch] >= v) { hi[at + ch] = v }
                        }
                    }
                }
                b = end
            }
            if ok {
                let state: Kind = lo[at].isNaN ? .hole : drawn == c || hi[at + c - 1] == 0 ? .samples : lo[at + c - 1] != 0 ? .averages : .someAverages
                return (state, k == want && b1 * Tiles.span(k) <= tiles.n)
            }
            for ch in 0..<c { lo[at + ch] = .nan; hi[at + ch] = .nan }
        }
        return (.loading, false)
    }
}
