import os
import SwiftUI
import UIKit

/// What the rest of the screen needs to know about where the signal is.
@MainActor @Observable
final class Playhead {
    @ObservationIgnored fileprivate(set) var sample = 0.0
    /// The readout, changed only when the words change.
    fileprivate(set) var text = ""
    /// Everything fits on the screen.
    fileprivate(set) var whole = false
    /// What can be done with the selected label where the playhead is.
    fileprivate(set) var can = Can()
    /// How many events of the read only layer that is selected are on screen.
    fileprivate(set) var near = 0
    struct Can: Equatable { var split = false, start = false, end = false }
    @ObservationIgnored weak var canvas: Timeline?
    @ObservationIgnored var fitHeight = UserDefaults.standard.object(forKey: "fitHeight") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fitHeight, forKey: "fitHeight"); canvas?.redraw() }
    }
    @ObservationIgnored var stacked: Bool? { didSet { canvas?.redraw() } }
}

/// The canvas: the whole recording on top, a ruler, the signal, and a track for every layer. The playhead stays in the
/// middle and the signal moves under it.
final class Timeline: UIView, UIGestureRecognizerDelegate {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    let model: Labeler
    let playhead: Playhead
    private var renderer: Renderer?

    // Where we are. Everything else follows from these two.
    private(set) var here = 0.0           // sample under the playhead
    private(set) var spp = 1.0              // samples per point
    private var placed = false

    // Motion
    private enum Motion {
        case still
        case coast(Double)                  // points per second
        case glide(from: (Double, Double), to: (Double, Double), began: CFTimeInterval, time: Double)
    }
    private var motion = Motion.still
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var dirty = true

    // Fingers
    enum Edge { case start, end, body }
    struct Drag { var key: String; var edge: Edge; var was: EventState; var now: EventState; var grab: Double; var snapped: Int? }
    private(set) var drag: Drag?
    private var finger = CGPoint.zero
    private enum Pan { case none, signal, strip }
    private var pan = Pan.none
    private var panFrom = 0.0
    private var panMoved: CFTimeInterval = 0
    private var pinchFrom = (spp: 1.0, anchor: 0.0)
    private var zoomFrom: (spp: Double, anchor: Double, x: Double, y: Double, moved: Bool)?
    private let panner = UIPanGestureRecognizer(), pincher = UIPinchGestureRecognizer()
    private let zoomer = UILongPressGestureRecognizer(), holder = UILongPressGestureRecognizer()

    // Drawing, see Drawing.swift
    let columns = Columns(), stripColumns = Columns()
    var yRange: [ClosedRange<Double>] = []  // by channel, eased towards what is on screen
    var yMoving = false
    var yKnown = false
    private var frames: [Double] = []
    private let timing = UserDefaults.standard.bool(forKey: "timing")

    init(_ model: Labeler, _ playhead: Playhead) {
        self.model = model
        self.playhead = playhead
        super.init(frame: .zero)
        let scale = UITraitCollection.current.displayScale
        renderer = Renderer(scale: scale > 0 ? scale : 3)
        metal.device = renderer?.device
        metal.pixelFormat = .bgra8Unorm
        metal.isOpaque = true
        metal.framebufferOnly = true
        contentScaleFactor = scale > 0 ? scale : 3
        backgroundColor = UIColor(red: 0.984, green: 0.988, blue: 0.992, alpha: 1)
        isMultipleTouchEnabled = true
        playhead.canvas = self
        gestures()
        model.onChange = { [weak self] in self?.changed() }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (v: Timeline, _) in v.renderer?.glyphs.clear(); v.redraw() }
        // The picture iOS takes for the app switcher is kept on disk, and recordings must not be.
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(away), name: UIApplication.didEnterBackgroundNotification, object: nil)
        c.addObserver(self, selector: #selector(back), name: UIApplication.willEnterForegroundNotification, object: nil)
        c.addObserver(self, selector: #selector(tight), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        changed()
    }
    required init?(coder: NSCoder) { fatalError() }

    private let cover = UIView()
    @objc private func away() {
        cover.backgroundColor = backgroundColor
        cover.frame = bounds
        addSubview(cover)
        link?.isPaused = true
        keepPlace()
    }
    @objc private func back() { cover.removeFromSuperview(); redraw() }
    @objc private func tight() { model.tiles?.trim(to: 24 << 20) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate(); link = nil
        guard window != nil else { return keepPlace() }
        let l = CADisplayLink(target: Weak(self), selector: #selector(Weak.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        redraw()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = contentScaleFactor
        metal.contentsScale = s
        metal.drawableSize = CGSize(width: (bounds.width * s).rounded(), height: (bounds.height * s).rounded())
        cover.frame = bounds
        if !placed { place() }
        limit()
        redraw()
    }

    private func changed() {
        model.tiles?.onLoad = { [weak self] in self?.redraw() }
        if !placed { place() }
        redraw()
    }

    // MARK: where we are

    var rec: Summary? { model.rec }
    var n: Double { Double(rec?.n_samples ?? 1) }
    func x(_ sample: Double) -> Double { bounds.width / 2 + (sample - here) / spp }
    func sample(_ x: Double) -> Double { here + (x - bounds.width / 2) * spp }
    private var fit: Double { n / max(1, bounds.width - 24) }
    private var tightest: Double { min(fit, 16 / max(1, bounds.width)) }

    private var placeKey: String { "place." + model.id }

    /// Where the person was last time, or the newest end of a recording that grows, or the start of one that does not.
    private func place() {
        guard let rec, bounds.width > 0 else { return }
        placed = true
        spp = min(fit, 600 * rec.sample_rate_hz / bounds.width)
        if let p = UserDefaults.standard.string(forKey: placeKey)?.split(separator: " ").compactMap({ Double($0) }), p.count == 2, p[0] <= n {
            here = p[0]; spp = min(max(p[1], tightest), fit)
        } else {
            here = rec.growing ? max(0, n - spp * bounds.width * 0.35) : min(n, spp * bounds.width * 0.35)
        }
    }
    private func keepPlace() { if placed { UserDefaults.standard.set("\(here) \(spp)", forKey: placeKey) } }

    private func limit() {
        guard placed else { return }
        spp = min(max(spp, tightest), max(fit, tightest))
        here = min(max(here, 0), n)
    }

    /// Glide to a sample, and to a zoom that shows `span` samples if there is one.
    func go(to s: Double, span: Double? = nil, time: Double = 0.35) {
        let z = span.map { min(max($0 / max(1, bounds.width), tightest), fit) } ?? spp
        let to = (min(max(s, 0), n), z)
        if UIAccessibility.isReduceMotionEnabled { (here, spp) = to; motion = .still; return redraw() }
        motion = .glide(from: (here, spp), to: to, began: CACurrentMediaTime(), time: time)
        redraw()
    }
    func show(_ e: EventState) {
        guard let t = rec?.times else { return }
        let a = t.sample(e.start), b = t.sample(e.end)
        go(to: (a + b) / 2, span: (b - a) * 1.5 + 20)
    }
    func showAll() { go(to: n / 2, span: fit * bounds.width, time: 0.5) }

    // MARK: every frame

    func redraw() { dirty = true; if window != nil, cover.superview == nil { link?.isPaused = false } }

    fileprivate func tick(_ l: CADisplayLink) {
        let now = l.targetTimestamp, dt = min(0.05, last == 0 ? 1.0 / 120 : now - last)
        last = now
        move(now, dt)
        guard dirty || yMoving else { last = 0; l.isPaused = true; return }
        dirty = false
        render(dt)
        if case .still = motion {} else { dirty = true }
        if drag != nil { dirty = true }
    }

    private func move(_ now: CFTimeInterval, _ dt: Double) {
        switch motion {
        case .still: break
        case .coast(let v):
            // the same slowing down as a scroll view
            let v2 = v * pow(0.998, dt * 1000)
            here -= v * dt * spp
            if here < 0 || here > n || abs(v2) < 5 { limit(); motion = .still; settled() } else { motion = .coast(v2) }
        case .glide(let from, let to, let began, let time):
            let u = min(1, max(0, (now - began) / time)), k = 1 - pow(1 - u, 3)
            spp = exp(log(from.1) + (log(to.1) - log(from.1)) * k)
            // keep the way even while the zoom changes
            let w = abs(from.1 - to.1) < 1e-9 * from.1 ? k : (spp - from.1) / (to.1 - from.1)
            here = from.0 + (to.0 - from.0) * w
            if u >= 1 { motion = .still; settled() }
        }
        if drag != nil { pull(now, dt) }
    }
    private func settled() { keepPlace(); UIAccessibility.post(notification: .layoutChanged, argument: nil) }

    private func render(_ dt: Double) {
        guard let renderer, rec != nil, model.tiles != nil, bounds.width > 0, bounds.height > 0 else { return }
        let t0 = CACurrentMediaTime()
        var scene = Shapes()
        draw(&scene, renderer.glyphs, dt)
        renderer.draw(scene, in: metal, size: bounds.size)
        if !renderer.glyphs.settled() { dirty = true }
        if timing {     // launch with -timing YES to see in the log what a frame costs
            frames.append(CACurrentMediaTime() - t0)
            if frames.count == 120 {
                let ms = frames.sorted().map { $0 * 1000 }
                Logger(subsystem: "label", category: "frames").notice("120 frames: median \(ms[60], format: .fixed(precision: 2)) ms, slowest \(ms[119], format: .fixed(precision: 2)) ms, \(scene.shapes.count) shapes, \(self.spp, format: .fixed(precision: 2)) samples per point")
                frames = []
            }
        }
        report()
    }

    /// Tell the rest of the screen, only about what is different.
    private func report() {
        guard let rec else { return }
        playhead.sample = here
        let words = rec.times.text(here, step: spp / rec.sample_rate_hz < 0.012 ? 0.01 : spp / rec.sample_rate_hz < 0.12 ? 0.1 : 1)
        if playhead.text != words { playhead.text = words }
        let whole = spp >= fit * 0.999
        if playhead.whole != whole { playhead.whole = whole }
        let can = Playhead.Can(split: model.canSplit(at: here), start: model.canStart(at: here), end: model.canEnd(at: here))
        if playhead.can != can { playhead.can = can }
        let near = model.selected.map { $0.source == model.user ? 0 : onScreen($0.source).count } ?? 0
        if playhead.near != near { playhead.near = near }
    }

    // MARK: fingers

    private func gestures() {
        panner.addTarget(self, action: #selector(onPan)); panner.maximumNumberOfTouches = 1
        pincher.addTarget(self, action: #selector(onPinch))
        zoomer.addTarget(self, action: #selector(onZoom)); zoomer.numberOfTapsRequired = 1; zoomer.minimumPressDuration = 0
        holder.addTarget(self, action: #selector(onHold)); holder.minimumPressDuration = 0.28
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap))
        let out = UITapGestureRecognizer(target: self, action: #selector(onTwo)); out.numberOfTouchesRequired = 2
        for g in [panner, pincher, zoomer, holder, tap, out] { g.delegate = self; addGestureRecognizer(g) }
    }

    /// A finger on a signal that is still moving stops it.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if case .still = motion {} else { motion = .still; caught = CACurrentMediaTime() }
    }
    private var caught: CFTimeInterval = 0

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard rec != nil else { return false }
        let p = g.location(in: self)
        if g === panner { return zoomFrom == nil && drag == nil }
        if g === zoomer { return !stripRect.contains(p) && handle(at: p) == nil }
        if g === holder { return zoomFrom == nil && drag == nil && handle(at: p) == nil && mine(at: p) != nil }
        return true
    }
    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        (a === panner && b === pincher) || (a === pincher && b === panner)
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: self), t = g.translation(in: self)
        switch g.state {
        case .began:
            motion = .still
            let from = CGPoint(x: p.x - t.x, y: p.y - t.y)
            if stripRect.insetBy(dx: 0, dy: -6).contains(from) {
                pan = .strip
            } else if let e = handle(at: from) {
                begin(e, at: from)
            } else {
                pan = .signal
                g.setTranslation(.zero, in: self)
                panFrom = here
            }
            if pan == .strip { jump(p.x) }
        case .changed:
            panMoved = CACurrentMediaTime()
            if drag != nil { finger = p; return redraw() }
            if pan == .strip { return jump(p.x) }
            guard pan == .signal, pincher.state != .changed, pincher.state != .began else { return }
            let c = panFrom - t.x * spp
            // past the ends it gives a little and comes back
            here = c < 0 ? -give(-c) : c > n ? n + give(c - n) : c
            redraw()
        case .ended, .cancelled, .failed:
            if drag != nil { finish(g.state == .ended); return }
            let was = pan
            pan = .none
            if here < 0 || here > n { return go(to: here, time: 0.3) }
            // iOS keeps the last speed for a finger that has come to rest, and that one wants to stay where it is
            let v = CACurrentMediaTime() - panMoved < 0.06 ? g.velocity(in: self).x : 0
            if was == .signal, g.state == .ended, abs(v) > 60, !UIAccessibility.isReduceMotionEnabled { motion = .coast(v); redraw() } else { settled() }
        default: break
        }
    }
    private func give(_ over: Double) -> Double {
        let d = over / spp, w = bounds.width
        return (1 - 1 / (d * 0.55 / w + 1)) * w * spp
    }
    private func jump(_ x: Double) {
        here = min(max((x - stripRect.minX) / stripRect.width, 0), 1) * n
        redraw()
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            guard drag == nil else { return }
            motion = .still
            pinchFrom = (spp, sample(g.location(in: self).x))
        case .changed:
            guard drag == nil, g.numberOfTouches >= 2 else { return }
            spp = min(max(pinchFrom.spp / g.scale, tightest), fit)
            here = pinchFrom.anchor - (g.location(in: self).x - bounds.width / 2) * spp
            limit(); redraw()
        case .ended, .cancelled:
            // the finger that stays goes on moving the signal from here
            panner.setTranslation(.zero, in: self)
            panFrom = here
            settled()
        default: break
        }
    }

    /// Tap twice to zoom in there. Keep the second tap down and slide to zoom with one thumb.
    @objc private func onZoom(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began: motion = .still; zoomFrom = (spp, sample(p.x), p.x, p.y, false)
        case .changed:
            guard var z = zoomFrom else { return }
            if !z.moved && abs(p.y - z.y) > 8 { z.moved = true; z.y = p.y; zoomFrom = z }
            guard z.moved else { return }
            spp = min(max(z.spp * exp(-(p.y - z.y) / 90), tightest), fit)
            here = z.anchor - (z.x - bounds.width / 2) * spp
            limit(); redraw()
        case .ended:
            guard let z = zoomFrom else { return }
            zoomFrom = nil
            if z.moved { return settled() }
            if let e = event(at: p), laneAt(p.y) != nil { return show(e.state) }
            let to = max(z.spp / 4, tightest)
            go(to: z.anchor - (z.x - bounds.width / 2) * to, span: to * bounds.width, time: 0.28)
        default: zoomFrom = nil
        }
    }
    @objc private func onTwo(_ g: UITapGestureRecognizer) {
        let a = sample(g.location(in: self).x), to = min(spp * 4, fit)
        go(to: a - (g.location(in: self).x - bounds.width / 2) * to, span: to * bounds.width, time: 0.28)
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        if stripRect.insetBy(dx: 0, dy: -6).contains(p) { return go(to: min(max((p.x - stripRect.minX) / stripRect.width, 0), 1) * n) }
        if CACurrentMediaTime() - caught < 0.3 { return }       // that tap was to stop the signal
        let hit = event(at: p)
        if let hit, hit.key != model.selection { tapFeel.selectionChanged() }
        model.select(hit?.key)
    }

    /// Hold a label of mine, then slide it.
    @objc private func onHold(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            guard let e = mine(at: p) else { return }
            model.select(e.key)
            grip.impactOccurred()
            begin((e, .body), at: p)
        case .changed: finger = p; redraw()
        case .ended: finish(true)
        default: finish(false)
        }
    }

    // MARK: pulling and sliding a label

    private let tapFeel = UISelectionFeedbackGenerator(), snapFeel = UIImpactFeedbackGenerator(style: .rigid), grip = UIImpactFeedbackGenerator(style: .medium)

    private func begin(_ e: (Event, Edge), at p: CGPoint) {
        guard let t = rec?.times else { return }
        let s = e.0.state, edge = t.sample(e.1 == .end ? s.end : s.start)
        drag = Drag(key: e.0.key, edge: e.1, was: s, now: s, grab: x(edge) - p.x)
        finger = p
        model.sync.held = true
        snapFeel.prepare()
        redraw()
    }

    /// Move what is held to the finger. Near the sides of the screen the signal comes along.
    private func pull(_ now: CFTimeInterval, _ dt: Double) {
        guard var d = drag, let t = rec?.times else { return }
        let zone = 44.0, w = bounds.width
        let push = finger.x < zone ? (finger.x - zone) / zone : finger.x > w - zone ? (finger.x - w + zone) / zone : 0
        if push != 0 { here = min(max(here + push * abs(push) * 900 * dt * spp, 0), n) }
        let length = t.sample(d.was.end) - t.sample(d.was.start)
        var s = sample(finger.x + d.grab)
        var snap: Double?
        let near = (d.snapped == nil ? 8.0 : 12.0) * spp
        for c in targets(d.key) + (push == 0 ? [here] : []) {
            for offset in d.edge == .body ? [0, length] : [0] {
                let at = c - offset
                if abs(at - s) <= near, snap == nil || abs(at - s) < abs(snap! - s) { snap = at }
            }
        }
        if let snap { s = snap }
        switch d.edge {
        case .start: d.now.start = t.ns(min(max(s, 0), t.sample(d.was.end) - 1))
        case .end: d.now.end = t.ns(max(min(s, n), t.sample(d.was.start) + 1))
        case .body:
            let a = min(max(s.rounded(), 0), n - length.rounded())
            d.now.start = t.ns(a); d.now.end = t.ns(a + length.rounded())
        }
        let mark = snap.map { t.ns($0) }
        if mark != d.snapped, mark != nil { snapFeel.impactOccurred(intensity: 0.7); snapFeel.prepare() }
        d.snapped = mark
        drag = d
    }

    private func targets(_ key: String) -> [Double] {
        guard let t = rec?.times else { return [] }
        let a = sample(0), b = sample(bounds.width)
        var out = [0, n]
        for e in model.events.values where e.key != key && !e.state.deleted {
            for s in [t.sample(e.state.start), t.sample(e.state.end)] where s >= a && s <= b { out.append(s) }
        }
        for m in model.marks { out.append(t.sample(m.start)) }
        return out
    }

    private func finish(_ keep: Bool) {
        guard let d = drag else { return }
        pull(CACurrentMediaTime(), 0)
        let now = drag?.now ?? d.now
        drag = nil
        model.sync.held = false
        if keep, now != d.was { model.set(d.key, start: now.start, end: now.end) }
        settled()
        redraw()
    }

    // MARK: what is under a finger

    var stripRect = CGRect.zero, plotRect = CGRect.zero, lanes: [Lane] = []
    struct Lane { var source: String; var y: Double; var h: Double; var mine: Bool }

    static let handleWidth = 22.0

    func laneAt(_ y: Double) -> Lane? { lanes.first { y >= $0.y && y < $0.y + $0.h } }

    private func handle(at p: CGPoint) -> (Event, Edge)? {
        guard let e = model.selected, model.selectedIsMine, let t = rec?.times, let l = lanes.first(where: \.mine),
              p.y > l.y - 14, p.y < l.y + l.h + 14 else { return nil }
        let a = x(t.sample(e.state.start)), b = x(t.sample(e.state.end)), w = Self.handleWidth
        // the handles sit outside the label, so a short one can still be held
        let toStart = abs(p.x - (a - w / 2)), toEnd = abs(p.x - (b + w / 2))
        guard min(toStart, toEnd) <= w / 2 + 12 else { return nil }
        return (e, toStart < toEnd ? .start : .end)
    }

    /// The label under a finger: in its own track, or in the signal, where only mine are drawn.
    private func event(at p: CGPoint) -> Event? {
        guard let t = rec?.times, p.y >= plotRect.minY else { return nil }
        let lane = laneAt(p.y)
        let source = lane?.source ?? model.user
        if lane == nil, p.y > plotRect.maxY { return nil }
        let rows = lane?.mine == true ? rows() : [:]
        var best: (Event, Double)?
        for e in model.events.values where !e.state.deleted && e.source == source {
            let a = x(t.sample(e.state.start)), b = x(t.sample(e.state.end))
            let slack = max(0, (lane == nil ? 0 : 30 - (b - a)) / 2)        // a sliver is hard to hit
            guard p.x >= a - slack, p.x <= b + slack else { continue }
            var far = max(0, a - p.x, p.x - b) * 1000 + (b - a)             // the nearest one, and of those the shortest
            if let r = rows[e.key], let l = lane { let h = l.h / Double(r.of); if Int((p.y - l.y) / h) != r.row { far += 1e6 } }
            if best == nil || far < best!.1 { best = (e, far) }
        }
        return best?.0
    }
    private func mine(at p: CGPoint) -> Event? {
        guard laneAt(p.y)?.mine == true, let e = event(at: p), e.source == model.user else { return nil }
        return e
    }

    /// Events of a layer that are on screen.
    func onScreen(_ source: String) -> [Event] {
        guard let t = rec?.times else { return [] }
        let a = t.ns(max(0, sample(0))), b = t.ns(max(0, sample(bounds.width)))
        return model.events.values.filter { !$0.state.deleted && $0.source == source && $0.state.end > a && $0.state.start < b }
    }

    /// Labels of mine that overlap share the track, one under the other.
    func rows() -> [String: (row: Int, of: Int)] {
        let mine = model.events.values.filter { !$0.state.deleted && $0.source == model.user }
            .sorted { ($0.state.start, $0.key) < ($1.state.start, $1.key) }
        var out: [String: (row: Int, of: Int)] = [:], group: [(String, Int)] = [], ends: [Int] = [], until = Int.min
        func close() { for (k, r) in group { out[k] = (r, max(1, ends.count)) }; group = []; ends = [] }
        for e in mine {
            let s = e.state
            if s.start >= until { close() }
            let r = ends.firstIndex { $0 <= s.start } ?? ends.count
            if r == ends.count { ends.append(s.end) } else { ends[r] = s.end }
            group.append((e.key, r))
            until = max(group.count == 1 ? Int.min : until, s.end)
        }
        close()
        return out
    }

    // MARK: VoiceOver, and finding things in tests

    override var isAccessibilityElement: Bool { get { false } set {} }
    override var accessibilityElements: [Any]? {
        get {
            guard let rec else { return nil }
            let t = rec.times
            var out: [Any] = []
            // the same elements every time, or VoiceOver loses its place
            var kept: [String: Clip] = [:]
            defer { clips = kept }
            func element(_ key: String) -> Clip { let e = clips[key] ?? Clip(accessibilityContainer: self); kept[key] = e; return e }
            let where_ = element("")
            where_.accessibilityLabel = "Signal"
            where_.accessibilityIdentifier = "signal"
            where_.accessibilityValue = t.text(here)
            where_.accessibilityTraits = .allowsDirectInteraction
            where_.accessibilityFrameInContainerSpace = plotRect
            out.append(where_)
            for l in lanes {
                for e in model.events.values.filter({ !$0.state.deleted && $0.source == l.source }).sorted(by: { $0.state.start < $1.state.start }) {
                    let a = x(t.sample(e.state.start)), b = x(t.sample(e.state.end))
                    guard b >= 0, a <= bounds.width else { continue }
                    let el = element(e.key)
                    el.accessibilityIdentifier = (l.mine ? "mine:" : "\(l.source):") + e.state.label
                    el.accessibilityLabel = e.state.label + (l.mine ? "" : ", \(l.source), read only")
                    el.accessibilityValue = "\(t.text(t.sample(e.state.start))) to \(t.text(t.sample(e.state.end)))"
                    el.accessibilityTraits = e.key == model.selection ? [.button, .selected] : .button
                    el.accessibilityFrameInContainerSpace = CGRect(x: max(0, a), y: l.y, width: max(2, min(bounds.width, b) - max(0, a)), height: l.h)
                    el.act = { [weak self] in self?.model.select(e.key) }
                    out.append(el)
                }
            }
            return out
        }
        set {}
    }
    private var clips: [String: Clip] = [:]
    private final class Clip: UIAccessibilityElement {
        var act: () -> Void = {}
        override func accessibilityActivate() -> Bool { act(); return true }
    }
}

/// A display link holds on to its target.
@MainActor
private final class Weak: NSObject {
    weak var view: Timeline?
    init(_ v: Timeline) { view = v }
    @objc func tick(_ l: CADisplayLink) { if let view { view.tick(l) } else { l.invalidate() } }
}

struct TimelineCanvas: UIViewRepresentable {
    let model: Labeler
    let playhead: Playhead
    func makeUIView(context: Context) -> Timeline { Timeline(model, playhead) }
    func updateUIView(_ v: Timeline, context: Context) { v.redraw() }
}
