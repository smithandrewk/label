import SwiftUI

@main
struct LabelApp: App {
    @State private var home = Home()

    var body: some Scene {
        WindowGroup {
            Group {
                if let c = home.connection {
                    RecordingsScreen(home: home, connection: c)
                } else {
                    ServerScreen(home: home)
                }
            }
            .preferredColorScheme(.light)
            .tint(Color(Ink.accent))
        }
    }
}

extension Color {
    init(_ c: RGBA) { self.init(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: Double(c.w)) }
}

/// Which Label the app talks to.
@MainActor @Observable
final class Home {
    struct Connection { var server: Server; var sync: Sync }
    private(set) var connection: Connection?

    init() {
        if let s = UserDefaults.standard.string(forKey: "server"), let url = Server.address(s) { open(url) }
    }

    private func open(_ url: URL) {
        let s = Server(url)
        connection = Connection(server: s, sync: Sync(s))
    }

    /// Only a server that answered is remembered.
    func connect(_ url: URL) async throws {
        _ = try await Server(url).recordings()
        connection?.sync.stop()
        UserDefaults.standard.set(url.absoluteString, forKey: "server")
        open(url)
    }

    func leave() {
        connection?.sync.stop()
        connection = nil
    }
}

struct ServerScreen: View {
    let home: Home
    @State private var typed = UserDefaults.standard.string(forKey: "server") ?? ""
    @State private var problem: String?
    @State private var trying = false
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Image(systemName: "waveform.path")
                    .font(.system(size: 40, weight: .semibold)).foregroundStyle(Color(Ink.accent))
                    .padding(.top, 48).accessibilityHidden(true)
                Text("Where is Label?").font(.largeTitle.bold())
                Text("Type the address of the computer that runs it. If you reach that computer over Tailscale, Tailscale has to be on.")
                    .foregroundStyle(.secondary)
                TextField("computer:8510", text: $typed)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).submitLabel(.go)
                    .focused($focused)
                    .font(.title3.monospaced())
                    .padding(14)
                    .background(Color(Ink.panel), in: .rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(problem == nil ? Color(Ink.rule) : .red))
                    .onSubmit(go)
                    .accessibilityIdentifier("address")
                if let problem { Text(problem).foregroundStyle(.red).font(.callout) }
                Button(action: go) {
                    Text(trying ? "Connecting…" : "Connect").font(.headline).frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent).disabled(trying || typed.isEmpty)
            }
            .padding(.horizontal, 24)
        }
        .background(Color(Ink.paper))
        .onAppear { focused = true }
    }

    private func go() {
        guard let url = Server.address(typed) else { problem = "That does not look like an address."; return }
        trying = true; problem = nil
        Task {
            do { try await home.connect(url) } catch { problem = "No answer from \(url.host() ?? typed). Check the address, and that Tailscale is on." }
            trying = false
        }
    }
}

struct RecordingsScreen: View {
    let home: Home
    let connection: Home.Connection
    @State private var all: [Summary] = []
    @State private var problem: String?
    @State private var loaded = false
    @State private var open: Summary?
    @State private var leaving = false
    @AppStorage("dataset") private var dataset = ""

    private var datasets: [String] { all.map(\.dataset).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
    private var shown: [Summary] { all.filter { dataset.isEmpty || !datasets.contains(dataset) || $0.dataset == dataset } }

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Section { Label(problem, systemImage: "wifi.slash").foregroundStyle(.secondary) }
                }
                if connection.sync.waiting > 0 {
                    Section { Label("\(connection.sync.waiting) \(connection.sync.waiting == 1 ? "change is" : "changes are") kept on this phone until Label can be reached.", systemImage: "arrow.up.circle") }
                }
                let growing = shown.filter(\.growing).sorted { $0.start_ns > $1.start_ns }
                if !growing.isEmpty { Section("Still recording") { ForEach(growing) { row($0) } } }
                let rest = Dictionary(grouping: shown.filter { !$0.growing }, by: \.dataset)
                ForEach(datasets.filter { rest[$0] != nil }, id: \.self) { d in
                    Section(d) { ForEach(rest[d]!.sorted { ($0.subject, $1.start_ns) < ($1.subject, $0.start_ns) }) { row($0) } }
                }
                if loaded, all.isEmpty { Text("No recordings yet.").foregroundStyle(.secondary) }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load() }
            .navigationTitle("Recordings")
            .toolbar {
                Menu {
                    if datasets.count > 1 {
                        Picker("Show", selection: $dataset) {
                            Text("Everything").tag("")
                            ForEach(datasets, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    Section(connection.server.base.host() ?? "") {
                        Button("Use another address", systemImage: "network") { if connection.sync.waiting > 0 { leaving = true } else { home.leave() } }
                    }
                } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("More")
            }
        }
        .alert("Not everything is saved yet", isPresented: $leaving) {
            Button("Stay", role: .cancel) {}
            Button("Use another address") { home.leave() }
        } message: {
            Text("\(connection.sync.waiting) \(connection.sync.waiting == 1 ? "change has" : "changes have") not reached \(connection.server.base.host() ?? "Label"). They stay on this phone and are sent when you use that address again.")
        }
        .task { while !Task.isCancelled { if open == nil { await load() }; try? await Task.sleep(for: .seconds(problem == nil ? 30 : 4)) } }
        .fullScreenCover(item: $open, onDismiss: { Task { await load() } }) { r in
            LabelerScreen(summary: r, connection: connection) { open = nil }
                .preferredColorScheme(.light).tint(Color(Ink.accent))
        }
    }

    private func load() async {
        do { all = try await connection.server.recordings(); problem = nil; loaded = true; connection.sync.kick() }
        catch { problem = "No answer from \(connection.server.base.host() ?? "Label"). Is Tailscale on?" }
    }

    private func row(_ r: Summary) -> some View {
        Button { open = r } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title(r)).font(.headline).foregroundStyle(Color(Ink.ink))
                    Spacer(minLength: 8)
                    Text(Times.length(r.seconds)).foregroundStyle(Color(Ink.soft)).monospacedDigit()
                }
                if !detail(r).isEmpty { Text(detail(r)).font(.subheadline).foregroundStyle(Color(Ink.soft)).multilineTextAlignment(.leading) }
            }
            .padding(.vertical, 2)
            .contentShape(.rect)
        }
        .accessibilityIdentifier("recording:\(r.name)")
    }
    private func title(_ r: Summary) -> String {
        if r.growing, r.clock == "wall", Calendar.current.isDateInToday(r.times.date(0)) { return "Today" }
        return r.name.wholeMatch(of: /\d{4}-\d\d-\d\d/) != nil && r.clock == "wall" ? r.times.day() : "\(r.subject) \(r.name)"
    }
    private func detail(_ r: Summary) -> String {
        var s = title(r).hasPrefix(r.subject) ? [] : [r.subject]
        if r.growing { s.append("up to \(r.times.text(Double(r.n_samples), step: 60))") }
        let counts = (r.event_counts ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        s += counts
        if r.duplicate_of != nil { s.append("a copy of another recording") }
        return s.joined(separator: " · ")
    }
}
