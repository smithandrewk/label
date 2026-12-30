import Foundation

struct Tag: Codable, Hashable, Identifiable {
    var name: String
    var color: String
    var ord: Int
    var layer_only: Int
    var id: String { name }
}

/// An event as the server has it. Times are nanoseconds from the start of the recording.
struct ServerEvent: Codable, Hashable {
    var id: String
    var recording_id: String
    var source: String
    var label: String
    var start_ns: Int
    var end_ns: Int
    var note: String?
    var version: Int
    var deleted: Bool
}

struct Summary: Codable, Hashable, Identifiable {
    var id: String
    var dataset: String
    var subject: String
    var name: String
    var sample_rate_hz: Double
    var channels: [String]
    var n_samples: Int
    var clock: String
    var start_ns: Int
    var levels: Int
    var duplicate_of: String?
    /// "open": still growing at its end.
    var feed: String?
    var rev: Int?
    var tz: String?
    var approx: String?
    var event_counts: [String: Int]?

    var growing: Bool { feed == "open" }
    var seconds: Double { Double(n_samples) / sample_rate_hz }
    /// Channels that are drawn; the last one may only say which samples are averages.
    var drawn: Int { channels.count - (approx == nil ? 0 : 1) }
    var times: Times { Times(self) }
}

struct Recording: Decodable {
    var summary: Summary
    var tile: Int
    var labels: [Tag]
    var events: [ServerEvent]
    var user: String

    private enum Keys: String, CodingKey { case tile, labels, events, user }
    init(from decoder: Decoder) throws {
        summary = try Summary(from: decoder)
        let c = try decoder.container(keyedBy: Keys.self)
        tile = try c.decode(Int.self, forKey: .tile)
        labels = try c.decode([Tag].self, forKey: .labels)
        events = try c.decode([ServerEvent].self, forKey: .events)
        user = try c.decode(String.self, forKey: .user)
    }
}

enum Failure: Error {
    /// No answer, or one that does not come from Label. Whether the request arrived is not known.
    case unreachable
    /// The event moved on since it was read. nil when it is not there any more.
    case conflict(ServerEvent?)
    /// Label understood and said no.
    case refused(String)
}

protocol EventAPI: Sendable {
    func recording(_ id: String) async throws -> Recording
    func create(_ rec: String, _ s: EventState) async throws -> ServerEvent
    func update(_ id: String, version: Int, _ s: EventState) async throws -> ServerEvent
    func delete(_ id: String, version: Int) async throws -> ServerEvent
    func restore(_ id: String, version: Int) async throws -> ServerEvent
    func addLabel(_ dataset: String, _ name: String) async throws -> [Tag]
}

/// Talks to one Label server. Nothing it reads is ever written to the phone: the session has no
/// cache, no cookies and no credentials on disk.
final class Server: EventAPI {
    let base: URL
    private let session: URLSession

    init(_ base: URL) {
        self.base = base
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForRequest = 12
        session = URLSession(configuration: c)
    }

    /// What people type: "computer", "computer:8510", "http://computer:8510/".
    static func address(_ typed: String) -> URL? {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        guard var c = URLComponents(string: s), let host = c.host, !host.isEmpty,
              c.scheme == "http" || c.scheme == "https" else { return nil }
        if c.port == nil && c.scheme == "http" { c.port = 8510 }
        c.path = ""; c.query = nil; c.fragment = nil
        return c.url
    }

    func recordings() async throws -> [Summary] { try await call("GET", "/api/recordings") }
    func recording(_ id: String) async throws -> Recording { try await call("GET", "/api/recordings/\(id)") }

    func create(_ rec: String, _ s: EventState) async throws -> ServerEvent {
        var b: [String: Any] = ["label": s.label, "start_ns": s.start, "end_ns": s.end]
        if let n = s.note { b["note"] = n }
        return try await call("POST", "/api/recordings/\(rec)/events", b)
    }
    func update(_ id: String, version: Int, _ s: EventState) async throws -> ServerEvent {
        try await call("PATCH", "/api/events/\(id)", ["version": version, "label": s.label, "start_ns": s.start, "end_ns": s.end])
    }
    func delete(_ id: String, version: Int) async throws -> ServerEvent {
        try await call("POST", "/api/events/\(id)/delete", ["version": version])
    }
    func restore(_ id: String, version: Int) async throws -> ServerEvent {
        try await call("POST", "/api/events/\(id)/restore", ["version": version])
    }
    func addLabel(_ dataset: String, _ name: String) async throws -> [Tag] {
        try await call("POST", "/api/labels", ["dataset": dataset, "name": name])
    }

    func tile(_ rec: String, _ level: Int, _ index: Int, query: String) async throws -> Data {
        let (data, res) = try await session.data(from: URL(string: "\(base)/api/recordings/\(rec)/tiles/\(level)/\(index)\(query)")!)
        guard (res as? HTTPURLResponse)?.statusCode == 200, data.count % 4 == 0 else { throw Failure.unreachable }
        return data
    }

    private struct Detail: Decodable { var detail: String? }
    private struct Current: Decodable { var current: ServerEvent? }

    private func call<T: Decodable>(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> T {
        var r = URLRequest(url: URL(string: "\(base)\(path)")!)
        r.httpMethod = method
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        guard let (data, res) = try? await session.data(for: r), let http = res as? HTTPURLResponse else { throw Failure.unreachable }
        let json = JSONDecoder()
        switch http.statusCode {
        case 200..<300:
            // A page from a hotel's sign in is also a 200, so an answer that does not read as Label's is no answer.
            guard let v = try? json.decode(T.self, from: data) else { throw Failure.unreachable }
            return v
        case 409:
            throw Failure.conflict((try? json.decode(Current.self, from: data))?.current)
        case 408, 429, 500...:
            throw Failure.unreachable
        default:
            guard (try? JSONSerialization.jsonObject(with: data)) != nil else { throw Failure.unreachable }
            if http.statusCode == 404 && path.hasPrefix("/api/events/") { throw Failure.conflict(nil) }
            throw Failure.refused((try? json.decode(Detail.self, from: data))?.detail ?? "Label answered \(http.statusCode)")
        }
    }
}
