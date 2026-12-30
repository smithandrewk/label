import XCTest
@testable import LabelPhone

@MainActor
final class SignalTests: XCTestCase {
    /// The server's pyramid, made here from samples: one channel, plus one that marks averages.
    private func pyramid(_ x: [[Float]], size: Int) -> [[Float]] {
        let c = x[0].count
        var out = [x.flatMap { $0 }], n = x.count, prev = x.map { $0.map { ($0, $0) } }
        while n > size {
            n = (n + 7) / 8
            prev = (0..<n).map { b in
                (0..<c).map { ch in
                    let part = prev[(b * 8)..<min(prev.count, b * 8 + 8)].map { $0[ch] }.filter { !$0.0.isNaN }
                    return part.isEmpty ? (.nan, .nan) : (part.map(\.0).min()!, part.map(\.1).max()!)
                }
            }
            out.append(prev.flatMap { $0.flatMap { [$0.0, $0.1] } })
        }
        return out
    }
    private func tiles(_ x: [[Float]], size: Int = 64) async -> Tiles {
        let p = pyramid(x, size: size), c = x[0].count
        let t = Tiles(n: x.count, channels: c, levels: p.count, size: size, rev: 0) { k, _ in
            let w = size * c * (k.level == 0 ? 1 : 2), a = p[k.level]
            return a[(k.index * w)..<min(a.count, (k.index + 1) * w)].withUnsafeBufferPointer { Data(buffer: $0) }
        }
        for l in 0..<p.count { for i in 0..<((t.bins[l] + size - 1) / size) { t.want(.init(level: l, index: i)) } }
        for _ in 0..<400 where t.peek(.init(level: 0, index: 0)) == nil || t.generation < (0..<p.count).reduce(0, { $0 + (t.bins[$1] + size - 1) / size }) { try? await Task.sleep(for: .milliseconds(5)) }
        return t
    }
    private func day() -> [[Float]] {
        (0..<5000).map { i in (1000..<1500).contains(i) ? [.nan, .nan] : [sin(Float(i) / 40) + (i == 3333 ? 9 : 0), (2000..<2400).contains(i) ? 1 : 0] }
    }

    func testColumnsShowEverySpikeHoleAndAverage() async {
        let x = day(), t = await tiles(x), c = Columns()
        for width in [1.0, 5.5, 8, 30, 64, 200] {
            c.update(t, first: -3, count: Int(5000 / width) + 8, width: width, drawn: 1)
            for i in 0..<c.count {
                let a = Double(i - 3) * width, b = a + width
                if b <= 0 || a >= 5000 { XCTAssertEqual(c.kind[i], .outside); continue }
                // a column may take in a whole bin at each side, never less than its own samples
                let own = x[max(0, Int(a.rounded(.up)))..<min(5000, max(Int(a.rounded(.up)), Int(b)))].map { $0[0] }.filter { !$0.isNaN }
                if let most = own.max() { XCTAssertGreaterThanOrEqual(c.hi[i * 2], most); XCTAssertLessThanOrEqual(c.lo[i * 2], own.min()!) }
                if a >= 1008, b <= 1488, width <= 64 { XCTAssertEqual(c.kind[i], .hole, "\(width) \(a)") }
                if a >= 2064, b <= 2336, width <= 64 { XCTAssertEqual(c.kind[i], .averages, "\(width) \(a)") }
            }
            XCTAssertEqual(c.hi.enumerated().filter { $0.offset % 2 == 0 && !$0.element.isNaN }.map(\.element).max(), x.map { $0[0] }.filter { !$0.isNaN }.max(), "the spike is seen at \(width)")
        }
    }

    func testMovingKeepsTheSameColumns() async {
        let t = await tiles(day()), a = Columns(), b = Columns()
        a.update(t, first: 0, count: 100, width: 7.3, drawn: 1)
        a.update(t, first: 41, count: 100, width: 7.3, drawn: 1)
        b.update(t, first: 41, count: 100, width: 7.3, drawn: 1)
        for i in 0..<200 where !(a.lo[i].isNaN && b.lo[i].isNaN) { XCTAssertEqual(a.lo[i], b.lo[i]); XCTAssertEqual(a.hi[i], b.hi[i]) }
        XCTAssertEqual(a.kind, b.kind)
    }

    func testAGrowingRecordingAsksAgainForWhatWasNotFull() async {
        var asked: [String] = [], have = 100
        let t = Tiles(n: 100, channels: 1, levels: 1, size: 64, rev: 0) { k, q in
            asked.append("\(k.level):\(k.index)\(q)")
            return Data(count: min(64, have - k.index * 64) * 4)
        }
        t.want(.init(level: 0, index: 0)); t.want(.init(level: 0, index: 1))
        for _ in 0..<100 where t.generation < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        have = 120
        t.grow(n: 120, levels: 1, rev: 0)
        t.want(.init(level: 0, index: 0)); t.want(.init(level: 0, index: 1))
        for _ in 0..<100 where t.peek(.init(level: 0, index: 1))?.count != 56 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(asked, ["0:0", "0:1?n=100", "0:1?n=120"])
        XCTAssertEqual(t.peek(.init(level: 0, index: 1))?.count, 56)
    }

    func testTimes() {
        var r = Summary(id: "r", dataset: "d", subject: "s", name: "n", sample_rate_hz: 25, channels: ["x"], n_samples: 100, clock: "wall",
                        start_ns: 1_798_606_800 * 1_000_000_000, levels: 1, tz: "America/New_York")
        let t = r.times
        XCTAssertEqual(t.dayStart, 0, "midnight in New York")
        for s in [0, 1, 12345, 2_159_999] { XCTAssertEqual(t.sample(t.ns(Double(s))), Double(s), accuracy: 1e-6) }
        XCTAssertEqual(t.text(25 * 3600 * 9 + 24, step: 0.01).filter(\.isNumber), "9000096")
        XCTAssertEqual(t.text(25 * 3600 * 9 + 24, step: 1).filter(\.isNumber), "90000")
        r.clock = "synthetic"
        XCTAssertEqual(r.times.text(25 * 3661, step: 1), "1:01:01")
        XCTAssertEqual(Times.length(3599.7), "1 h")
        XCTAssertEqual(Times.length(220), "3 min 40 s")
        XCTAssertEqual(Times.length(9.97), "10 s")
    }

    func testAddresses() {
        XCTAssertEqual(Server.address("computer")?.absoluteString, "http://computer:8510")
        XCTAssertEqual(Server.address(" http://computer:9000/#/r/1 ")?.absoluteString, "http://computer:9000")
        XCTAssertNil(Server.address("ftp://x")); XCTAssertNil(Server.address("  "))
    }
}
