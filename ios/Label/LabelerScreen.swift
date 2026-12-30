import SwiftUI

struct LabelerScreen: View {
    let summary: Summary
    let connection: Home.Connection
    let close: () -> Void
    @State private var model: Labeler
    @State private var playhead = Playhead()
    @State private var relabeling = false
    @State private var naming = false
    @State private var newName = ""
    @State private var going = false
    @State private var goTo = Date.now
    @State private var fitHeight = UserDefaults.standard.object(forKey: "fitHeight") as? Bool ?? true
    @Environment(\.verticalSizeClass) private var tall
    @Environment(\.scenePhase) private var phase

    init(summary: Summary, connection: Home.Connection, close: @escaping () -> Void) {
        self.summary = summary; self.connection = connection; self.close = close
        _model = State(initialValue: Labeler(summary.id, server: connection.server, sync: connection.sync))
    }

    private var flat: Bool { tall == .compact }
    private var rec: Summary { model.rec ?? summary }

    var body: some View {
        VStack(spacing: 0) {
            top
            ZStack {
                TimelineCanvas(model: model, playhead: playhead)
                    .ignoresSafeArea(edges: flat ? .horizontal : [])
                if case .failed(let why) = model.phase { opening(why) }
            }
            .overlay(alignment: .bottom) { messages }
            if flat {
                HStack(spacing: 8) { time; tools }.padding(.top, 4)
            } else {
                time.padding(.top, 6)
                tools.padding(.top, 6).padding(.bottom, 4)
            }
        }
        .background(Color(Ink.paper).ignoresSafeArea())
        .statusBarHidden(flat)
        .task(id: phase == .background) { if phase != .background { await model.run() } }
        .onDisappear { model.close() }
        .onChange(of: model.selection) { relabeling = false }
        .alert("New label", isPresented: $naming) {
            TextField("What happened", text: $newName).textInputAutocapitalization(.never)
            Button("Cancel", role: .cancel) {}
            Button(relabeling ? "Use it" : "Start it") {
                guard let n = model.addTag(newName) else { return }
                if relabeling { model.relabel(n); relabeling = false }
                else if !model.marks.contains(where: { $0.label == n }) { model.mark(n, at: playhead.sample) }
            }
        }
        .sheet(isPresented: $going) { jump }
        .sensoryFeedback(.impact(weight: .medium), trigger: model.marks)
    }

    // MARK: top

    private var top: some View {
        HStack(spacing: 4) {
            Button(action: close) { Image(systemName: "chevron.left").font(.title3.weight(.semibold)).frame(width: 44, height: flat ? 34 : 44) }
                .accessibilityLabel("All recordings")
            VStack(alignment: .leading, spacing: 0) {
                Text(rec.clock == "wall" ? rec.times.day() : rec.name).font(.headline)
                if !flat { Text(under).font(.caption).foregroundStyle(Color(Ink.soft)) }
            }
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            if flat { Text(under).font(.caption).foregroundStyle(Color(Ink.soft)).lineLimit(1).padding(.leading, 6) }
            Spacer(minLength: 4)
            state
            Menu {
                Toggle("Fit height to the signal", systemImage: "arrow.up.and.down", isOn: $fitHeight)
                if rec.drawn > 1 {
                    Toggle("A row for each channel", systemImage: "rectangle.split.1x2", isOn: Binding(get: { playhead.stacked ?? (rec.drawn > 3) }, set: { playhead.stacked = $0 }))
                }
                Button("Show all of it", systemImage: "arrow.left.and.right") { playhead.canvas?.showAll() }
                if rec.clock == "wall" { Button("Go to a time", systemImage: "clock", action: ask) }
            } label: { Image(systemName: "ellipsis").font(.title3.weight(.semibold)).frame(width: 44, height: flat ? 34 : 44) }
                .accessibilityLabel("View")
        }
        .foregroundStyle(Color(Ink.ink))
        .padding(.horizontal, 4)
        .onChange(of: fitHeight) { playhead.fitHeight = fitHeight }
    }

    private var under: String {
        [rec.subject, rec.growing ? "growing, up to \(rec.times.text(Double(rec.n_samples), step: 60))" : Times.length(rec.seconds)].joined(separator: " · ")
    }

    /// Whether the labels are on the server yet.
    @ViewBuilder private var state: some View {
        let sync = connection.sync
        if sync.unkept {
            pill("Not kept: phone is full", "exclamationmark.triangle.fill", .red)
        } else if !sync.reachable {
            pill(sync.waiting > 0 ? "\(sync.waiting) waiting" : "No connection", "wifi.slash", Color(RGBA(hex: "9a5b00")))
        } else if sync.waiting > 0 {
            pill("Saving", "arrow.up", .secondary)
        }
    }
    private func pill(_ s: String, _ icon: String, _ c: Color) -> some View {
        Label(s, systemImage: icon).font(.caption.weight(.medium)).foregroundStyle(c).lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 5).background(c.opacity(0.1), in: .capsule)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityIdentifier("state")
    }

    private func opening(_ why: String) -> some View {
        VStack(spacing: 14) {
            Text(why).multilineTextAlignment(.center)
            Button("Try again") { Task { await model.look() } }.buttonStyle(.bordered)
        }
        .padding(24)
    }

    // MARK: messages

    @ViewBuilder private var messages: some View {
        VStack(spacing: 8) {
            if let p = model.problems.first { problem(p) }
            if let n = model.note {
                Text(n).font(.callout).foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Color(Ink.ink), in: .rect(cornerRadius: 10)).transition(.opacity)
                    .accessibilityIdentifier("note")
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 118)
        .animation(.easeOut(duration: 0.2), value: model.note)
    }

    private func problem(_ p: Problem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(p.reason == nil ? "“\(p.mine.label)” was changed somewhere else" : "“\(p.mine.label)” was not saved").font(.headline)
            Text(p.reason ?? (p.theirs == nil ? "It is not there any more. Your change was not saved." : "What you see now is that version. Your change was not saved."))
                .font(.subheadline)
            if !p.mine.deleted {
                let t = rec.times
                Text("Yours: \(p.mine.label), \(t.text(t.sample(p.mine.start))) to \(t.text(t.sample(p.mine.end)))").font(.subheadline).foregroundStyle(.secondary)
            }
            HStack {
                Button("OK") { model.dismiss(p) }.buttonStyle(.borderedProminent)
                if !p.mine.deleted { Button("Add mine next to it") { model.keepMine(p) }.buttonStyle(.bordered) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(Ink.panel), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(Ink.rule)))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
    }

    // MARK: time, undo, next

    private var time: some View {
        HStack(spacing: 0) {
            icon("backward.end.fill", "Previous label") { step(false) }
            icon("forward.end.fill", "Next label") { step(true) }
            Spacer(minLength: 0)
            Button(action: ask) { TimeText(playhead: playhead) }
                .allowsHitTesting(rec.clock == "wall")
                .accessibilityIdentifier("time").accessibilityHint("Go to a time")
            Spacer(minLength: 0)
            icon("arrow.uturn.backward", "Undo", off: !model.canUndo) { model.undo() }
            icon("arrow.uturn.forward", "Redo", off: !model.canRedo) { model.redo() }
        }
        .foregroundStyle(Color(Ink.ink))
        .padding(.horizontal, 8)
        .frame(maxWidth: flat ? 330 : .infinity)
    }

    private func icon(_ name: String, _ says: String, off: Bool = false, _ f: @escaping () -> Void) -> some View {
        Button(action: f) { Image(systemName: name).font(.system(size: 18, weight: .semibold)).frame(width: 46, height: 44).contentShape(.rect) }
            .disabled(off).opacity(off ? 0.28 : 1).accessibilityLabel(says)
    }

    private func step(_ forward: Bool) {
        guard let e = model.neighbor(of: playhead.sample, forward: forward) else { return model.say(forward ? "No label after this one." : "No label before this one.") }
        if model.selection != nil { model.select(e.key) }
        playhead.canvas?.go(to: rec.times.sample(e.state.start))
    }

    private func ask() { goTo = rec.times.date(playhead.sample); going = true }

    private var jump: some View {
        let t = rec.times, range = t.date(0)...t.date(Double(rec.n_samples))
        return VStack(spacing: 12) {
            DatePicker("Go to", selection: $goTo, in: range, displayedComponents: rec.seconds > 86_400 ? [.date, .hourAndMinute] : .hourAndMinute)
                .datePickerStyle(.wheel).labelsHidden().environment(\.timeZone, t.zone)
            Button { going = false; playhead.canvas?.go(to: goTo.timeIntervalSince(t.date(0)) * t.rate) } label: { Text("Go there").font(.headline).frame(maxWidth: .infinity, minHeight: 32) }
                .buttonStyle(.borderedProminent)
        }
        .padding(20)
        .presentationDetents([.height(320)]).presentationDragIndicator(.visible)
    }

    // MARK: tools

    /// What can be done now: labels to start and end, or what the selected one can take.
    private var tools: some View {
        Group {
            if model.phase != .open { Color.clear }
            else if let e = model.selected, !relabeling { model.selectedIsMine ? AnyView(mine) : AnyView(theirs(e)) }
            else { chips }
        }
        .frame(height: flat ? 50 : 66)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var chips: some View {
        HStack(spacing: 8) {
            names
            Button { newName = ""; naming = true } label: {     // beside the row, so it never slides out of reach
                Group {
                    if model.tags.isEmpty { Label("New label", systemImage: "plus").font(.body.weight(.medium)).frame(maxWidth: .infinity) }
                    else { Image(systemName: "plus").font(.headline).frame(width: 50) }
                }
                .frame(height: 50).background(Color(Ink.outside), in: .rect(cornerRadius: 14)).contentShape(.rect)
            }
            .accessibilityLabel("New label")
            .padding(.trailing, 12)
        }
        .foregroundStyle(Color(Ink.ink))
    }

    private var names: some View {
        ScrollViewReader { row in ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if relabeling {
                    Button { relabeling = false } label: { Image(systemName: "xmark").font(.headline).frame(width: 44, height: 50) }.accessibilityLabel("Keep the label")
                }
                ForEach(model.tags) { t in
                    Chip(tag: t, mark: relabeling ? nil : model.marks.first { $0.label == t.name }, on: relabeling && model.selected?.state.label == t.name, rec: rec, playhead: playhead) {
                        if relabeling { model.relabel(t.name); relabeling = false } else { model.mark(t.name, at: playhead.sample) }
                    } cancel: { model.cancelMark(t.name) }
                    .id(t.name)
                }
            }
            .padding(.leading, 12)
        }
        .scrollIndicators(.hidden)
        .task {     // one that was still going when the recording was closed; the row has to be laid out first
            try? await Task.sleep(for: .milliseconds(50))
            if let m = model.marks.last { row.scrollTo(m.label, anchor: .center) }
        }
        // it gets wider when it is started, and the button that ends it has to stay in sight
        .onChange(of: model.marks) { old, new in
            guard let m = new.last, !old.contains(m) else { return }
            Task { withAnimation(.snappy(duration: 0.2)) { row.scrollTo(m.label, anchor: .center) } }       // once it has its new width
        } }
    }

    private var mine: some View {
        bar {
            tool("Split", "scissors", off: !playhead.can.split) { model.split(at: playhead.sample) }
            tool("Start here", "arrow.right.to.line", off: !playhead.can.start) { model.start(at: playhead.sample) }
            tool("End here", "arrow.left.to.line", off: !playhead.can.end) { model.end(at: playhead.sample) }
            tool("Label", "tag") { relabeling = true }
            tool("Delete", "trash") { model.delete() }
        }
    }

    private func theirs(_ e: Event) -> some View {
        bar {
            tool("Copy to mine", "plus.square.on.square") { model.copy([e]) }
            if playhead.near > 1 { tool("Copy all \(playhead.near) here", "square.stack") { model.copy(playhead.canvas?.onScreen(e.source) ?? []) } }
            tool("Show it", "arrow.left.and.right") { playhead.canvas?.show(e.state) }
        }
    }

    private func bar<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 0) {
            Button { model.select(nil) } label: { Image(systemName: "chevron.down").font(.headline).frame(width: 44).frame(maxHeight: .infinity).background(Color(Ink.outside), in: .rect(cornerRadius: 12)) }
                .accessibilityLabel("Done").padding(.trailing, 4)
            c()
        }
        .foregroundStyle(Color(Ink.ink))
        .padding(.horizontal, 10)
    }

    private func tool(_ name: String, _ icon: String, off: Bool = false, _ f: @escaping () -> Void) -> some View {
        Button(action: f) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 20, weight: .medium)).frame(height: 24)
                Text(name).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8).dynamicTypeSize(...DynamicTypeSize.xLarge)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
        }
        .disabled(off).opacity(off ? 0.28 : 1)
    }
}

/// Apart from the rest, because it changes while the signal moves.
private struct TimeText: View {
    let playhead: Playhead
    var body: some View {
        Text(playhead.text).font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

private struct Chip: View {
    let tag: Tag
    let mark: Mark?
    let on: Bool
    let rec: Summary
    let playhead: Playhead
    let tap: () -> Void
    let cancel: () -> Void

    var body: some View {
        let c = RGBA(hex: tag.color)
        HStack(spacing: 0) {
            Button(action: tap) {
                HStack(spacing: 8) {
                    if mark != nil { Image(systemName: "stop.fill").font(.footnote) } else { Circle().fill(Color(c)).frame(width: 12, height: 12) }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(mark == nil ? tag.name : "End \(tag.name)").font(.body.weight(.semibold))
                        if let mark { Long(mark: mark, rec: rec, playhead: playhead) }
                    }
                }
                .padding(.leading, 14).padding(.trailing, mark == nil ? 16 : 6).frame(height: 50).contentShape(.rect)
            }
            .accessibilityIdentifier("chip:\(tag.name)")
            if mark != nil {
                Button(action: cancel) { Image(systemName: "xmark").font(.footnote.weight(.bold)).frame(width: 38, height: 50).contentShape(.rect) }
                    .accessibilityLabel("Do not mark \(tag.name)")
            }
        }
        .foregroundStyle(mark == nil ? Color(Ink.ink) : Color(c.on))
        .background(mark == nil ? Color(c.alpha(on ? 0.3 : 0.13)) : Color(c), in: .rect(cornerRadius: 14))
        .overlay { if on { RoundedRectangle(cornerRadius: 14).stroke(Color(c), lineWidth: 2) } }
    }

    private struct Long: View {
        let mark: Mark, rec: Summary, playhead: Playhead
        var body: some View {
            let _ = playhead.text       // look again when the readout changes
            Text(Times.length(abs(playhead.sample - rec.times.sample(mark.start)) / rec.sample_rate_hz)).font(.caption).monospacedDigit()
        }
    }
}
