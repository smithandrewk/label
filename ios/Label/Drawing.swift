import UIKit

/// What a frame looks like. Points everywhere; the signal sits on whole pixels.
extension Timeline {
    private static let gap = 10.0

    private func font(_ size: Double, _ weight: UIFont.Weight = .regular, digits: Bool = false) -> UIFont {
        let most = UITraitCollection(preferredContentSizeCategory: min(traitCollection.preferredContentSizeCategory, .accessibilityLarge))
        let s = UIFontMetrics(forTextStyle: .caption1).scaledValue(for: size, compatibleWith: most)
        return digits ? .monospacedDigitSystemFont(ofSize: s, weight: weight) : .systemFont(ofSize: s, weight: weight)
    }

    private func arrange() -> (ruler: Double, name: UIFont) {
        let W = bounds.width, H = bounds.height, name = font(11, .semibold)
        let flat = H < 330, line = ceil(name.lineHeight)
        let side = max(12, safeAreaInsets.left, safeAreaInsets.right)
        stripRect = CGRect(x: side, y: 6, width: max(1, W - 2 * side), height: flat ? 30 : 46)
        let ruler = line + 8
        var others = Set(model.events.values.lazy.filter { !$0.state.deleted }.map(\.source))
        others.remove(model.user)
        let rest = others.sorted()
        var mineH = max(flat ? 34 : 46, line * 2 + 8), restH = line + 9
        let top = stripRect.maxY + 6 + ruler
        // the signal keeps at least 45 percent of the height
        let most = (H - top) * 0.55, need = mineH + restH * Double(rest.count) + Self.gap
        if need > most { let k = most / need; mineH *= k; restH *= k }
        let bottom = H - mineH - restH * Double(rest.count) - Self.gap
        plotRect = CGRect(x: 0, y: top, width: W, height: max(20, bottom - top))
        lanes = [Lane(source: model.user, y: plotRect.maxY + 4, h: mineH, mine: true)]
        for (i, s) in rest.enumerated() { lanes.append(Lane(source: s, y: plotRect.maxY + 4 + mineH + Double(i) * restH + 2, h: restH, mine: false)) }
        return (ruler, name)
    }

    func draw(_ g: inout Shapes, _ words: Glyphs, _ dt: Double) {
        guard let rec, let tiles = model.tiles else { return }
        let (rulerH, name) = arrange()
        let W = bounds.width, plot = plotRect, t = rec.times, c = tiles.channels, drawn = rec.drawn
        let colors = Dictionary(model.allTags.map { ($0.name, RGBA(hex: $0.color)) }, uniquingKeysWith: { a, _ in a })
        let color = { (l: String) in colors[l] ?? Ink.faint }

        // the columns, one pixel wide each
        let px = 1 / contentScaleFactor, width = spp * px
        let first = Int(floor(sample(0) / width)), count = Int(ceil(W / px)) + 2
        let shift = ((Double(first) * width - sample(0)) / spp / px).rounded() * px
        ask(tiles, width)
        columns.update(tiles, first: first, count: count, width: width, drawn: drawn)
        let stacked = playhead.stacked ?? (drawn > 3)
        fitHeight(tiles, drawn, stacked, dt)

        // the signal's ground: paper where there is a recording, grey past its ends
        g.rect(0, plot.minY, W, plot.height, Ink.panel)
        let x0 = x(0), x1 = x(n)
        if x0 > 0 { g.rect(0, plot.minY, x0, plot.height, Ink.outside) }
        if x1 < W { g.rect(x1, plot.minY, W - x1, plot.height, Ink.outside) }
        runs(columns) { kind, a, b in
            let l = Double(a) * px + shift, w = Double(b - a) * px
            if kind == .hole {
                g.rect(l, plot.minY, w, plot.height, Ink.outside)
                g.hatch(l, plot.minY, max(w, px), plot.height, Ink.hole, phase: (sample(l) / spp).truncatingRemainder(dividingBy: 8))
            }
            if kind == .averages { g.rect(l, plot.minY, w, plot.height, Ink.average) }
        }

        // the ruler
        let secs = spp / t.rate, step = Times.step(secs * max(86, words.word(t.text(0, step: 1), font(11, digits: true)).size.width + 22))
        let small = Times.step(secs * 13)
        let offset = t.dayStart
        let y0 = plot.minY - rulerH
        if small < step, (step / small).truncatingRemainder(dividingBy: 1) < 1e-6 {
            var k = ceil((sample(0) / t.rate + offset) / small)
            while true {
                let s = (k * small - offset) * t.rate; k += 1
                if s > sample(W) || s > n { break }
                if s >= 0 { g.rect(x(s) - 0.5, plot.minY - 4, 1, 4, Ink.rule) }
            }
        }
        var k = ceil((sample(0) / t.rate + offset) / step) - 1
        let rulerFont = font(11, digits: true)
        while true {
            let s = (k * step - offset) * t.rate; k += 1
            if s > sample(W) + 60 * spp || s > n { break }
            if s < 0 { continue }
            let at = (x(s) / px).rounded() * px, w = words.word(t.text(s, step: step), rulerFont)
            g.rect(at, plot.minY, px, plot.height, Ink.grid)
            g.rect(at, plot.minY - 6, px, 6, Ink.faint)
            g.text(w, at - w.size.width / 2, y0 + (rulerH - 6) / 2, Ink.faint)
        }

        // my labels behind the signal, and the one that is selected whoever made it
        var shown: [String: EventState] = [:]
        for e in model.events.values where !e.state.deleted { shown[e.key] = drag?.key == e.key ? drag!.now : e.state }
        for e in model.events.values {
            guard let s = shown[e.key], e.source == model.user || e.key == model.selection else { continue }
            let a = x(t.sample(s.start)), b = x(t.sample(s.end)), on = e.key == model.selection
            guard b >= 0, a <= W else { continue }
            g.rect(a, plot.minY, max(1, b - a), plot.height, color(s.label).alpha(on ? 0.2 : 0.1))
            for edge in [a, b] { g.rect(edge - (on ? 1 : 0.5), plot.minY, on ? 2 : 1, plot.height, color(s.label).alpha(0.9)) }
        }
        for m in model.marks {
            let a = min(x(t.sample(m.start)), W / 2), b = max(x(t.sample(m.start)), W / 2)
            g.rect(a, plot.minY, b - a, plot.height, color(m.label).alpha(0.2))
            g.rect(x(t.sample(m.start)) - 1, plot.minY, 2, plot.height, color(m.label))
        }

        signal(&g, tiles, words, name, c, drawn, stacked, shift, px)

        // tracks
        g.rect(0, plot.maxY, W, bounds.height - plot.maxY, Ink.paper)
        g.rect(0, plot.maxY, W, px, Ink.rule)
        for l in lanes { track(&g, l, shown, color, words, name) }

        strip(&g, tiles, drawn, stacked, shown, color)

        // the playhead, over everything
        let mid = (W / 2 / px).rounded() * px
        g.round(CGRect(x: mid - 1, y: plot.minY - 6, width: 2, height: lanes.last!.y + lanes.last!.h - plot.minY + 6), 1, Ink.ink)
        g.round(CGRect(x: mid - 5, y: plot.minY - 9, width: 10, height: 10), 5, Ink.ink)

        if shown.isEmpty || !model.events.values.contains(where: { $0.source == model.user && !$0.state.deleted }), model.marks.isEmpty {
            let w = words.word(model.tags.isEmpty ? "Your labels go here" : "Tap a label below to start one at the playhead", font(12)), l = lanes[0]
            let left = max(12, (W - w.size.width) / 2)
            g.rect(left - 8, l.y + l.h / 2 - w.size.height / 2, w.size.width + 16, w.size.height, Ink.outside)
            g.text(w, left, l.y + l.h / 2, Ink.faint, room: W - 16)
        }
        if let e = model.selected, let s = shown[e.key], e.source == model.user { handles(&g, e, s, color(s.label), words) }
    }

    /// Fetch what this view needs: the level that fits, a bit to both sides, and the coarser one around it first.
    private func ask(_ tiles: Tiles, _ width: Double) {
        let want = Columns.level(width, tiles.levels)
        var keep: Set<Tiles.Key> = []
        func ring(_ level: Int, _ more: Int) {
            guard level < tiles.levels else { return }
            let span = Double(Tiles.span(level) * tiles.size)
            let a = Int(floor(sample(0) / span)) - more, b = Int(floor(sample(bounds.width) / span)) + more
            guard a <= b else { return }
            let mid = (a + b) / 2
            // from the outside in, because what is asked for last comes first
            for i in (a...b).sorted(by: { abs($0 - mid) > abs($1 - mid) }) {
                let k = Tiles.Key(level: level, index: i)
                keep.insert(k); tiles.want(k)
            }
        }
        ring(want, 1)
        if want + 1 < tiles.levels { ring(want + 1, 0) }
        tiles.keep { keep.contains($0) || $0.level >= tiles.levels - 3 }
    }

    private func runs(_ c: Columns, _ f: (Columns.Kind, Int, Int) -> Void) {
        var a = 0
        while a < c.count {
            var b = a + 1
            while b < c.count, c.kind[b] == c.kind[a] { b += 1 }
            f(c.kind[a], a, b)
            a = b
        }
    }

    /// The height follows what is on screen, but it glides there: quickly when something would stick out, slowly back.
    private func fitHeight(_ tiles: Tiles, _ drawn: Int, _ stacked: Bool, _ dt: Double) {
        var lo = [Float](repeating: .infinity, count: drawn), hi = [Float](repeating: -.infinity, count: drawn)
        let c = tiles.channels
        func take(_ col: Columns) {
            for i in 0..<col.count { for ch in 0..<drawn {
                let u = col.lo[i * c + ch], v = col.hi[i * c + ch]
                if u < lo[ch] { lo[ch] = u }
                if v > hi[ch] { hi[ch] = v }
            } }
        }
        take(playhead.fitHeight ? columns : stripColumns)
        if !stacked { let a = lo.min()!, b = hi.max()!; for ch in 0..<drawn { lo[ch] = a; hi[ch] = b } }
        yMoving = false
        let fresh = yRange.count != drawn
        if fresh { yRange = Array(repeating: -1...1, count: drawn) }
        for ch in 0..<drawn where lo[ch].isFinite && hi[ch].isFinite {
            let pad = max(Double(hi[ch] - lo[ch]) * 0.06, 0.01)
            let a = Double(lo[ch]) - pad, b = Double(hi[ch]) + pad, r = yRange[ch]
            if fresh || !yKnown { yRange[ch] = a...b; continue }
            func ease(_ from: Double, _ to: Double, out: Bool) -> Double {
                let k = 1 - exp(-dt / (out ? 0.05 : 0.25))
                return abs(to - from) < (b - a) * 0.002 ? to : from + (to - from) * k
            }
            let l = ease(r.lowerBound, a, out: a < r.lowerBound), h = ease(r.upperBound, b, out: b > r.upperBound)
            if l != a || h != b { yMoving = true }
            yRange[ch] = l...max(h, l + 1e-6)
        }
        yKnown = yKnown || lo.contains { $0.isFinite }
    }

    private func signal(_ g: inout Shapes, _ tiles: Tiles, _ words: Glyphs, _ name: UIFont, _ c: Int, _ drawn: Int, _ stacked: Bool, _ shift: Double, _ px: Double) {
        let plot = plotRect, W = bounds.width, band = stacked ? plot.height / Double(drawn) : plot.height
        func y(_ v: Float, _ ch: Int) -> Double {
            let r = yRange[ch]
            return plot.minY + (stacked ? Double(ch + 1) * band : band) - (Double(v) - r.lowerBound) / (r.upperBound - r.lowerBound) * band
        }
        // what the height means
        if !stacked, let r = yRange.first {
            let raw = (r.upperBound - r.lowerBound) / max(2, plot.height / 80), p = pow(10, floor(log10(raw)))
            let step = [1, 2, 5, 10].map { $0 * p }.first { $0 >= raw * (1 - 1e-9) } ?? 10 * p
            let digits = max(0, Int(ceil(-log10(step) - 1e-9))), f = font(10, digits: true)
            var i = ceil(r.lowerBound / step)
            while i * step < r.upperBound {
                let at = y(Float(i * step), 0), w = words.word(String(format: "%.\(digits)f", i * step + 0).replacingOccurrences(of: "-", with: "\u{2212}"), f)
                g.rect(0, (at / px).rounded() * px, W, px, Ink.grid)
                if at - w.size.height > plot.minY + 14 { g.text(w, W - w.size.width - 5, at - w.size.height / 2, Ink.faint) }
                i += 1
            }
        }
        if columnsAreFine(tiles) {
            // few enough samples: draw the samples themselves
            let size = tiles.size, a = max(0, Int(floor(sample(0))) - 1), b = min(tiles.n - 1, Int(ceil(sample(W))) + 1)
            guard a <= b else { return }
            for ch in 0..<drawn {
                var before: (Double, Double)?
                var i = a
                while i <= b {
                    let k = i / size, end = min(b, (k + 1) * size - 1)
                    guard let arr = tiles.peek(.init(level: 0, index: k)) else { before = nil; i = end + 1; continue }
                    while i <= end {
                        let at = (i - k * size) * c
                        guard at + c <= arr.count, !arr[at + ch].isNaN else { before = nil; i += 1; continue }
                        let p = (x(Double(i)), y(arr[at + ch], ch))
                        if let q = before { g.line(q.0, q.1, p.0, p.1, 1.5, Ink.channels[ch % 6]) }
                        // a dot for each sample once they are far apart, but not for an average
                        if spp < 0.16, drawn == c || arr[at + c - 1] == 0 { g.round(CGRect(x: p.0 - 2.5, y: p.1 - 2.5, width: 5, height: 5), 2.5, Ink.channels[ch % 6]) }
                        before = p
                        i += 1
                    }
                }
            }
        } else {
            for ch in 0..<drawn {
                let color = Ink.channels[ch % 6].alpha(drawn > 3 && !stacked ? 0.75 : 0.9)
                var pLo = Float.nan, pHi = Float.nan
                for i in 0..<columns.count {
                    var a = columns.lo[i * c + ch], b = columns.hi[i * c + ch]
                    if a.isNaN { pLo = .nan; pHi = .nan; continue }
                    let a0 = a, b0 = b
                    // reach to the column before, so the line has no gaps
                    if !pHi.isNaN { if pHi < a { a = pHi }; if pLo > b { b = pLo } }
                    let top = y(b, ch), low = y(a, ch), h = max(1.4, low - top)
                    g.rect(Double(i) * px + shift, (top + low - h) / 2, px, h, color)
                    pLo = a0; pHi = b0
                }
            }
        }
        // the names of the channels
        var at = 8.0
        for ch in 0..<drawn {
            let w = words.word(rec!.channels[ch], name)
            if stacked, ch > 0 { g.rect(0, plot.minY + Double(ch) * band, W, px, Ink.rule) }
            let mid = plot.minY + (stacked ? Double(ch) * band : 0) + 12
            g.round(CGRect(x: at - 4, y: mid - w.size.height / 2 - 1, width: w.size.width + 8, height: w.size.height + 2), 5, Ink.panel.alpha(0.8))
            g.text(w, at, mid, Ink.channels[ch % 6])
            if !stacked { at += w.size.width + 12 }
        }
    }

    private func columnsAreFine(_ tiles: Tiles) -> Bool {
        guard spp / contentScaleFactor < 0.5 else { return false }
        let a = Int(max(0, sample(0) - 1)) / tiles.size, b = Int(max(0, min(n - 1, sample(bounds.width) + 1))) / tiles.size
        return a <= b && (a...b).allSatisfy { tiles.peek(.init(level: 0, index: $0)) != nil }
    }

    private func track(_ g: inout Shapes, _ l: Lane, _ shown: [String: EventState], _ color: (String) -> RGBA, _ words: Glyphs, _ name: UIFont) {
        guard let t = rec?.times else { return }
        let W = bounds.width, px = 1 / contentScaleFactor
        if l.mine { g.rect(0, l.y - 2, W, l.h + 4, Ink.outside) } else { g.rect(0, l.y + l.h - px, W, px, Ink.rule) }
        let rows = l.mine ? rows() : [:]
        var seen: [(Event, EventState, Double, Double)] = []
        for e in model.events.values where e.source == l.source {
            guard let s = shown[e.key] else { continue }
            let a = x(t.sample(s.start)), b = x(t.sample(s.end))
            if b >= -30, a <= W + 30 { seen.append((e, s, a, b)) }
        }
        seen.sort { ($0.3 - $0.2, $0.0.key) > ($1.3 - $1.2, $1.0.key) }     // short ones on top
        let tall = l.mine ? [:] : crowded(seen.map { ($0.0.key, $0.1.label, $0.2, $0.3) })
        for (e, s, a, b) in seen {
            let on = e.key == model.selection, r = rows[e.key] ?? (0, 1), c = color(s.label)
            let h0 = l.h / Double(r.of), top = l.y + Double(r.row) * h0 + 1
            let h = (h0 - 2) * (tall[e.key] ?? 1), box = CGRect(x: a, y: top + h0 - 2 - h, width: max(2, b - a), height: h)
            if l.mine {
                g.round(box.insetBy(dx: b - a > 4 ? 0.5 : 0, dy: 0), 6, c)
            } else {
                // thinner and pale: these can be looked at, not pulled
                let thin = box.insetBy(dx: 0, dy: min(3, h / 5))
                g.round(thin, 3, c.alpha(b - a < 6 ? 0.8 : 0.28))
                if on { g.round(thin, 3, Ink.ink, stroke: 1.5) }
            }
            let left = max(a, 0) + 7, room = min(b, W) - left - 5
            if h > 11, let w = fitting(s.label, name, room, words) { g.text(w, left, box.midY, l.mine ? c.on : Ink.ink) }
        }
        for m in model.marks where l.mine {
            // still going: from where it was started to the playhead
            let a = x(t.sample(m.start)), box = CGRect(x: min(a, W / 2), y: l.y + 1, width: max(2, abs(a - W / 2)), height: l.h - 2), c = color(m.label)
            g.round(box, 6, c.alpha(0.55))
            g.round(box, 6, c, stroke: 2)
            let left = max(box.minX, 0) + 7
            if let w = fitting(m.label, name, min(box.maxX, W) - left - 5, words) { g.text(w, left, box.midY, Ink.ink) }
        }
        // the name of a read only layer, with a lock, wherever no event covers it
        if !l.mine {
            let lock = words.symbol("lock.fill", 8), w = words.word(l.source, name), wide = lock.size.width + w.size.width + 14
            let right = CGRect(x: W - wide - 4, y: l.y + 3, width: wide, height: l.h - 6)
            g.round(right, 4, Ink.paper)
            g.text(lock, right.minX + 5, right.midY, Ink.faint)
            g.text(w, right.minX + lock.size.width + 8, right.midY, Ink.faint)
        }
    }

    /// As much of a word as fits, or nothing when that says nothing.
    private func fitting(_ s: String, _ f: UIFont, _ room: Double, _ words: Glyphs) -> Glyphs.Word? {
        guard room > 14 else { return nil }
        var cut = s, w = words.word(s, f)
        while w.size.width > room {
            cut.removeLast()
            if cut.count < 3 { return nil }
            w = words.word(cut.trimmingCharacters(in: .whitespaces) + "…", f)
        }
        return w
    }

    /// Short pieces that run together on screen would look like one long one. Each run gets a height instead: the share
    /// of the run its pieces really cover.
    private func crowded(_ seen: [(String, String, Double, Double)]) -> [String: Double] {
        var out: [String: Double] = [:], runs: [String: [(String, Double, Double)]] = [:]
        func close(_ r: [(String, Double, Double)]) {
            guard r.count > 1 else { return }
            let wide = max(1, r.last!.2 - r[0].1), there = r.reduce(0) { $0 + $1.2 - $1.1 }
            for e in r { out[e.0] = min(1, max(0.2, there / wide)) }
        }
        for (key, label, a, b) in seen.filter({ $0.3 - $0.2 < 6 }).sorted(by: { $0.2 < $1.2 }) {
            if let l = runs[label]?.last, a - max(l.2, l.1 + 2) < 1 { runs[label]!.append((key, a, b)) }
            else { close(runs[label] ?? []); runs[label] = [(key, a, b)] }
        }
        runs.values.forEach(close)
        return out
    }

    /// Handles outside the label at both ends, and what the edge that is being pulled says.
    private func handles(_ g: inout Shapes, _ e: Event, _ s: EventState, _ c: RGBA, _ words: Glyphs) {
        guard let t = rec?.times, let l = lanes.first(where: \.mine) else { return }
        let a = x(t.sample(s.start)), b = x(t.sample(s.end)), w = Self.handleWidth, W = bounds.width
        let row = rows()[e.key] ?? (0, 1), h = l.h / Double(row.of), top = l.y + Double(row.row) * h
        let box = CGRect(x: a - w, y: top - 3, width: b - a + 2 * w, height: h + 6)
        g.round(box, 9, Ink.ink, stroke: 3)
        for (left, edge) in [(a - w, Edge.start), (b, Edge.end)] {
            let held = drag?.edge == edge
            g.round(CGRect(x: left, y: top - 3, width: w, height: h + 6), 9, Ink.ink)
            // square where it meets the label
            g.rect(edge == .start ? left + w / 2 : left, top - 3, w / 2, h + 6, Ink.ink)
            g.round(CGRect(x: left + w / 2 - 1.5, y: top + h / 2 - 9, width: 3, height: 18), 1.5, held ? c : RGBA(1, 1, 1, 0.95))
        }
        guard let d = drag else { return }
        let secs = spp / t.rate, step = secs < 0.012 ? 0.01 : secs < 0.12 ? 0.1 : 1.0
        let long = Times.length(Double(s.end - s.start) / 1e9)
        let at = d.edge == .end ? s.end : s.start
        let word = words.word(t.text(t.sample(at), step: step) + "  ·  " + long, font(13, .semibold, digits: true))
        let bw = word.size.width + 20, bh = word.size.height + 12
        let mid = d.edge == .body ? (a + b) / 2 : x(t.sample(at))
        let left = min(max(mid - bw / 2, 8), W - bw - 8), y = l.y - bh - 14
        g.round(CGRect(x: left, y: y, width: bw, height: bh), 9, Ink.ink)
        g.text(word, left + 10, y + bh / 2, RGBA(1, 1, 1, 1))
        if d.snapped != nil, d.edge != .body { g.rect(mid - 1, plotRect.minY, 2, plotRect.height, Ink.accent) }
    }

    /// The whole recording, and where we are in it.
    private func strip(_ g: inout Shapes, _ tiles: Tiles, _ drawn: Int, _ stacked: Bool, _ shown: [String: EventState], _ color: (String) -> RGBA) {
        guard let t = rec?.times else { return }
        let r = stripRect, c = tiles.channels, px = 1 / contentScaleFactor, count = max(1, Int(r.width / px)), width = n / Double(count)
        // the coarsest level that still has a bin for nearly every column
        var level = tiles.levels - 1
        while level > 0, tiles.bins[level] < count / 2 { level -= 1 }
        for i in 0..<((tiles.bins[level] + tiles.size - 1) / tiles.size) { tiles.want(.init(level: level, index: i)) }
        stripColumns.update(tiles, first: 0, count: count, width: width, drawn: drawn, level: level)
        g.round(r.insetBy(dx: -4, dy: -3), 8, Ink.outside)
        let foot = 7.0, h = r.height - foot
        runs(stripColumns) { kind, a, b in
            if kind == .hole { g.hatch(r.minX + Double(a) * px, r.minY, max(px, Double(b - a) * px), h, Ink.hole, phase: Double(a) * px) }
            if kind == .averages { g.rect(r.minX + Double(a) * px, r.minY, Double(b - a) * px, h, Ink.average) }
        }
        var lo = [Float](repeating: .infinity, count: drawn), hi = [Float](repeating: -.infinity, count: drawn)
        for i in 0..<count { for ch in 0..<drawn { lo[ch] = min(lo[ch], stripColumns.lo[i * c + ch].isNaN ? .infinity : stripColumns.lo[i * c + ch]); hi[ch] = max(hi[ch], stripColumns.hi[i * c + ch].isNaN ? -.infinity : stripColumns.hi[i * c + ch]) } }
        let least = lo.min()!, most = hi.max()!
        for ch in 0..<drawn {
            let a0 = stacked ? lo[ch] : least, b0 = stacked ? hi[ch] : most, k = h / Double(max(b0 - a0, 1e-6)), ink = Ink.channels[ch % 6].alpha(0.5)
            for i in 0..<count {
                let a = stripColumns.lo[i * c + ch], b = stripColumns.hi[i * c + ch]
                if a.isNaN { continue }
                let top = r.minY + h - Double(b - a0) * k
                g.rect(r.minX + Double(i) * px, top, px, max(px, Double(b - a) * k), ink)
            }
        }
        let at = { (s: Double) in r.minX + s / self.n * r.width }
        for e in model.events.values {
            guard let s = shown[e.key], e.source == model.user else { continue }
            let a = at(t.sample(s.start)), b = at(t.sample(s.end))
            g.round(CGRect(x: a, y: r.maxY - 4, width: max(2, b - a), height: 4), 1.5, color(s.label))
        }
        for m in model.marks { g.round(CGRect(x: at(t.sample(m.start)) - 1, y: r.maxY - 4, width: 3, height: 4), 1.5, color(m.label)) }
        // the part that is on screen, never so narrow that it cannot be seen
        let mid = at(min(max(here, 0), n)), half = max(3, bounds.width * spp / n * r.width / 2)
        let a = max(r.minX - 2, mid - half), b = min(r.maxX + 2, mid + half)
        g.round(CGRect(x: a, y: r.minY - 3, width: b - a, height: r.height + 6), 5, Ink.ink.alpha(0.08))
        g.round(CGRect(x: a, y: r.minY - 3, width: b - a, height: r.height + 6), 5, Ink.ink, stroke: 2)
    }
}
