import Foundation

/// Samples, nanoseconds and the clock on the wall for one recording.
struct Times: Equatable {
    let rate: Double
    let startNs: Int
    let wall: Bool
    let zone: TimeZone
    /// Seconds from midnight to the start of the recording, so marks on the ruler fall on round times.
    let dayStart: Double

    init(_ r: Summary) {
        rate = r.sample_rate_hz
        startNs = r.start_ns
        wall = r.clock == "wall"
        zone = r.tz.flatMap(TimeZone.init(identifier:)) ?? .current
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let d = Date(timeIntervalSince1970: Double(startNs) / 1e9)
        dayStart = wall ? d.timeIntervalSince(cal.startOfDay(for: d)) : 0
    }

    func ns(_ sample: Double) -> Int { Int((sample.rounded() * 1e9 / rate).rounded()) }
    func sample(_ ns: Int) -> Double { Double(ns) * rate / 1e9 }
    func date(_ sample: Double) -> Date { Date(timeIntervalSince1970: Double(startNs) / 1e9 + sample / rate) }

    private static var formatters: [String: DateFormatter] = [:]
    private func format(_ template: String, _ d: Date) -> String {
        let k = template + zone.identifier
        let f = Self.formatters[k] ?? {
            let f = DateFormatter()
            f.timeZone = zone
            f.setLocalizedDateFormatFromTemplate(template)
            Self.formatters[k] = f
            return f
        }()
        return f.string(from: d)
    }

    /// The time at a sample, as fine as `step` seconds asks for.
    func text(_ sample: Double, step: Double = 1) -> String {
        let t = sample / rate
        guard wall else { return Self.elapsed(t, step: step) }
        // rounded down to what is shown, or 9:59:59.96 would read as 9:59:60.0
        if step >= 1 { return format(step < 60 ? "jmmss" : "jmm", date(sample + 1e-6)) }
        let whole = (Double(startNs) / 1e9 + t + 1e-6), digits = step < 0.1 ? 2 : 1, p = pow(10, Double(digits))
        let s = format("jmmss", Date(timeIntervalSince1970: whole.rounded(.down)))
        let part = "." + String(format: "%0\(digits)d", Int(((whole - whole.rounded(.down)) * p).rounded(.down)))
        // after the last digit of the seconds, before any AM or PM
        guard let last = s.lastIndex(where: \.isNumber) else { return s + part }
        return String(s[...last]) + part + String(s[s.index(after: last)...])
    }

    func day() -> String { wall ? format("EEEMMMd", date(0)) : "" }

    static func elapsed(_ t: Double, step: Double) -> String {
        let t = max(0, t + 1e-6), h = Int(t / 3600), m = Int(t / 60) % 60
        let s = t.truncatingRemainder(dividingBy: 60)
        let sec = step >= 1 ? String(format: "%02d", Int(s)) : step >= 0.1 ? String(format: "%04.1f", (s * 10).rounded(.down) / 10) : String(format: "%05.2f", (s * 100).rounded(.down) / 100)
        return "\(h):" + String(format: "%02d", m) + ":" + sec
    }

    static func length(_ seconds: Double) -> String {
        let s = max(0, seconds)
        if s < 1 { return "\(Int((s * 1000).rounded())) ms" }
        if s < 9.95 { return String(format: "%.1f s", s) }
        let r = Int(s.rounded())
        if r < 60 { return "\(r) s" }
        if r < 3600 { return r % 60 == 0 ? "\(r / 60) min" : "\(r / 60) min \(r % 60) s" }
        let m = Int((s / 60).rounded())
        return m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min"
    }

    /// The distance between marks on the ruler, at least `raw` seconds.
    static func step(_ raw: Double) -> Double {
        [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200]
            .first { $0 >= raw } ?? 86400
    }
}
