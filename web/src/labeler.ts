import { api, ApiError, Ev, Label, Recording } from "./api";
import { FANOUT, Tiles } from "./tiles";

// View coordinates are samples (floats). Event times are ns from recording start.
type Mode =
  | { kind: "idle" }
  | { kind: "pan"; x0: number; v0: number; moved: boolean; tapEv: Ev | null }
  | { kind: "create"; x0: number; s0: number; s1: number }
  | { kind: "move"; id: string; x0: number; s0: number; s1: number; moved: boolean }
  | { kind: "resize"; id: string; edge: "start" | "end" }
  | { kind: "pinch" }
  | { kind: "overview" };

type Op =
  | { t: "create"; id: string }
  | { t: "update"; id: string; before: Fields; after: Fields }
  | { t: "delete"; id: string }
  | { t: "copy"; ids: string[] };
type Fields = { label: string; start_ns: number; end_ns: number };

const AXIS_H = 22;
const LANE_H = 24;
const MIN_SPAN = 16; // samples
const LOOK_S = 20; // how often to ask a growing recording for more

export interface LabelerHooks { neighbor: (dir: 1 | -1) => string | null; back: () => void }

export class Labeler {
  private rec!: Recording;
  private tiles!: Tiles;
  private events = new Map<string, Ev>();
  private labels: Label[] = [];
  private user = "";
  private rate = 1;
  private nsPerSample = 1;
  private v0 = 0;
  private v1 = 1;
  private yLo = -1;
  private yHi = 1;
  private autoscale = recall("tall") !== "0";
  private stacked = false;
  private chLo: number[] = [];
  private chHi: number[] = [];
  private sel: string | null = null;
  private curLabel = "";
  private drawMode = false;
  private mode: Mode = { kind: "idle" };
  private pointers = new Map<number, { x: number; y: number }>();
  private pinch0: { d: number; mid: number; v0: number; v1: number } | null = null;
  private undoStack: Op[] = [];
  private redoStack: Op[] = [];
  private saving = 0;
  private looking = false;
  private saves = 0; // counts every save, so an answer that was on its way meanwhile is not taken for news
  private vis = 1; // channels that are drawn; the last one may only say which samples are averages
  private look = 0;
  private dayStart = 0; // seconds between midnight and the start of the recording, so ticks fall on round times
  private clocks = new Map<string, Intl.DateTimeFormat>();
  private hatch: CanvasPattern | null = null;
  private dirty = true;
  private raf = 0;
  private colors: Record<string, string> = {};
  private stats = { opened: 0, firstFrame: 0, sharp: 0, frames: [] as number[] };
  private showStats = false;
  private disposed = false;

  private root: HTMLElement;
  private overview!: HTMLCanvasElement;
  private main!: HTMLCanvasElement;
  private status!: HTMLElement;
  private chips!: HTMLElement;
  private toast!: HTMLElement;
  private help!: HTMLElement;
  private ro!: ResizeObserver;
  private onKeyBound = (e: KeyboardEvent) => this.onKey(e);
  private onShow = () => { if (!document.hidden) this.more(); };

  constructor(root: HTMLElement, private hooks: LabelerHooks) { this.root = root; }

  async open(id: string, at = new URLSearchParams()) {
    this.stats.opened = performance.now();
    this.root.innerHTML = `<div class="lab">
      <header class="bar">
        <button data-act="back" title="All recordings (Esc twice)">←</button>
        <div class="title"><b class="t-sub"></b> <span class="t-name"></span> <span class="t-meta"></span></div>
        <div class="spacer"></div>
        <button data-act="prev" title="Previous recording (k)">‹</button>
        <button data-act="next" title="Next recording (j)">›</button>
        <button data-act="help" title="Keys (?)">?</button>
      </header>
      <canvas class="overview"></canvas>
      <canvas class="main"></canvas>
      <div class="tools">
        <div class="chips"></div>
        <div class="spacer"></div>
        <button data-act="draw" title="Drag on the signal to mark an event (d)">Draw</button>
        <button data-act="tall" title="Fit the height to what is on screen (a)">Fit height</button>
        <button data-act="copy" title="Copy selected into your layer (c)">Copy</button>
        <button data-act="copyvis" title="Copy every visible event of that layer into yours (C)">Copy visible</button>
        <button data-act="del" title="Delete (Del)">Delete</button>
        <button data-act="undo" title="Undo (u)">Undo</button>
        <button data-act="redo" title="Redo (U)">Redo</button>
        <button data-act="fit" title="Whole recording (0)">Show all</button>
      </div>
      <footer class="status"></footer>
      <div class="toast" hidden></div>
      <div class="help" hidden></div>
    </div>`;
    const q = <T extends Element>(s: string) => this.root.querySelector(s) as T;
    this.overview = q(".overview");
    this.main = q(".main");
    this.status = q(".status");
    this.chips = q(".chips");
    this.toast = q(".toast");
    this.help = q(".help");
    this.help.innerHTML = HELP;
    this.root.querySelectorAll<HTMLButtonElement>("button[data-act]").forEach((b) =>
      b.addEventListener("click", () => this.act(b.dataset.act!)));

    const rec = await api.recording(id);
    if (this.disposed) return;
    this.rec = rec;
    this.user = rec.user;
    this.rate = rec.sample_rate_hz;
    this.nsPerSample = 1e9 / this.rate;
    this.labels = rec.labels;
    this.curLabel = this.mine()[0]?.name ?? "";
    this.vis = rec.channels.length - (rec.approx ? 1 : 0);
    if (rec.clock === "wall") {
      const p = Object.fromEntries(this.clock({ hour: "numeric", minute: "numeric", second: "numeric", hourCycle: "h23" })
        .formatToParts(rec.start_ns / 1e6).map((x) => [x.type, Number(x.value)]));
      this.dayStart = p.hour * 3600 + p.minute * 60 + p.second + (rec.start_ns / 1e9) % 1;
    }
    rec.events.forEach((e) => this.events.set(e.id, e));
    this.tiles = new Tiles(rec.id, rec.n_samples, rec.channels.length, rec.levels, rec.tile, rec.rev, () => this.invalidate());
    this.tiles.want(rec.levels - 1, 0);
    this.v0 = 0;
    this.v1 = rec.n_samples;
    this.stacked = this.vis > 3;
    q<HTMLElement>(".t-sub").textContent = `${rec.subject}`;
    q<HTMLElement>(".t-name").textContent = rec.name;
    this.renderMeta();
    const t = Number(at.get("at")), span = Number(at.get("for")) || 600;
    if (at.get("at") && rec.clock === "wall") {
      const mid = (t - rec.start_ns / 1e9) * this.rate, half = (span * this.rate) / 2;
      this.setView(mid - half, mid + half);
      if (mid > rec.n_samples) this.flash(rec.feed === "open" ? "That moment has not come in yet. This is the newest there is." : "That is after the end of this recording.");
    }
    if (rec.feed === "open") {
      this.look = window.setInterval(() => { if (!document.hidden) this.more(); }, LOOK_S * 1000);
      document.addEventListener("visibilitychange", this.onShow);
    }
    this.renderChips();
    this.readColors();
    this.bind();
    this.invalidate();
  }

  dispose() {
    this.disposed = true;
    cancelAnimationFrame(this.raf);
    window.removeEventListener("keydown", this.onKeyBound);
    clearInterval(this.look);
    clearTimeout(this.keepT);
    document.removeEventListener("visibilitychange", this.onShow);
    this.ro?.disconnect();
  }

  // ------------------------------------------------------------ growing

  /** What came in since: samples at the end, holes filled, the feed's layers, labels made on another screen. */
  private async more() {
    if (this.looking || this.saving) return; // an answer from the middle of a save may be older than the save
    const saves = this.saves;
    let r: Recording;
    this.looking = true;
    try { r = await api.recording(this.rec.id); } catch { return; } // next time
    finally { this.looking = false; }
    if (this.disposed || this.saving || saves !== this.saves || this.mode.kind !== "idle") return;
    const was = this.rec, whole = this.v0 <= 0 && this.v1 >= was.n_samples;
    if (r.n_samples !== was.n_samples || r.rev !== was.rev || r.levels !== was.levels) {
      this.tiles.grow(r.n_samples, r.levels, r.rev);
      this.rec = r;
      this.tiles.get(r.levels - 1, 0);
      if (whole) this.setView(0, r.n_samples); // otherwise what is on screen stays where it is
    }
    this.rec = r;
    const gone = [...this.events.values()].filter((e) => e.deleted); // undo still needs these
    this.events = new Map([...gone, ...r.events].map((e) => [e.id, e]));
    if (this.sel && !this.events.has(this.sel)) this.sel = null;
    if (JSON.stringify(r.labels) !== JSON.stringify(this.labels) && !this.chips.querySelector("input")) {
      this.labels = r.labels;
      this.curLabel ||= this.mine()[0]?.name ?? "";
      this.renderChips();
    }
    if (r.feed !== "open") clearInterval(this.look);
    this.renderMeta();
    this.invalidate();
  }

  private renderMeta() {
    const r = this.rec;
    this.root.querySelector(".t-meta")!.textContent = [
      r.feed === "open" ? `growing, up to ${this.clock({ hour: "numeric", minute: "2-digit" }).format(r.start_ns / 1e6 + r.n_samples / this.rate * 1000)}` : fmtDur(r.n_samples / this.rate),
      `${this.rate} Hz`, r.channels.slice(0, this.vis).join(" "),
      r.clock === "synthetic" ? "no clock" : "", r.duplicate_of ? "DUPLICATE" : ""].filter(Boolean).join(" · ");
  }

  /** The address remembers where you are, so a reload, or the phone dropping the page, brings you back. */
  private keepT = 0;
  private keepPlace() {
    clearTimeout(this.keepT);
    if (this.rec.clock !== "wall") return;
    this.keepT = window.setTimeout(() => {
      const whole = this.v0 <= 0 && this.v1 >= this.rec.n_samples;
      const mid = this.rec.start_ns / 1e9 + (this.v0 + this.v1) / 2 / this.rate, path = location.hash.split("?")[0];
      history.replaceState(null, "", whole ? path : `${path}?at=${mid.toFixed(2)}&for=${((this.v1 - this.v0) / this.rate).toFixed(2)}`);
    }, 400);
  }

  private clock(o: Intl.DateTimeFormatOptions) {
    const k = JSON.stringify(o);
    if (!this.clocks.has(k)) this.clocks.set(k, new Intl.DateTimeFormat(undefined, { ...o, timeZone: this.rec.tz ?? undefined }));
    return this.clocks.get(k)!;
  }

  private mine() { return this.labels.filter((l) => !l.layer_only); }

  // ------------------------------------------------------------ setup

  private bind() {
    window.addEventListener("keydown", this.onKeyBound);
    this.ro = new ResizeObserver(() => this.invalidate());
    this.ro.observe(this.main);
    this.ro.observe(this.overview);
    const m = this.main;
    m.addEventListener("pointerdown", (e) => this.down(e));
    m.addEventListener("pointermove", (e) => this.move(e));
    m.addEventListener("pointerup", (e) => this.up(e));
    m.addEventListener("pointercancel", (e) => this.up(e, true));
    m.addEventListener("wheel", (e) => this.wheel(e), { passive: false });
    m.addEventListener("dblclick", (e) => {
      const hit = this.hitEvent(e.offsetX, e.offsetY);
      if (hit) this.zoomTo(hit.ev);
    });
    const o = this.overview;
    const ovGo = (e: PointerEvent) => {
      const s = (e.offsetX / o.clientWidth) * this.rec.n_samples;
      const span = this.v1 - this.v0;
      this.setView(s - span / 2, s + span / 2);
    };
    o.addEventListener("pointerdown", (e) => { o.setPointerCapture(e.pointerId); this.mode = { kind: "overview" }; ovGo(e); });
    o.addEventListener("pointermove", (e) => { if (this.mode.kind === "overview") ovGo(e); });
    o.addEventListener("pointerup", () => { this.mode = { kind: "idle" }; });
  }

  private readColors() {
    const cs = getComputedStyle(document.documentElement);
    for (const k of ["c0", "c1", "c2", "c3", "c4", "c5", "ink", "faint", "rule", "grid", "paper", "sel", "accent", "hole", "avg"])
      this.colors[k] = cs.getPropertyValue(`--${k}`).trim() || "#888";
  }

  private renderChips() {
    this.chips.innerHTML = "";
    this.mine().forEach((l, i) => {
      const b = document.createElement("button");
      b.className = "chip" + (l.name === this.curLabel ? " on" : "");
      b.style.setProperty("--chip", l.color);
      b.innerHTML = `<span class="k">${i + 1}</span>${esc(l.name)}`;
      b.addEventListener("click", () => this.pickLabel(i));
      this.chips.appendChild(b);
    });
    const add = document.createElement("button");
    add.className = "chip add";
    add.textContent = "+ label";
    add.addEventListener("click", () => this.addLabelInline(add));
    this.chips.appendChild(add);
  }

  private addLabelInline(btn: HTMLButtonElement) {
    const input = document.createElement("input");
    input.className = "chip-input";
    input.placeholder = "new label";
    btn.replaceWith(input);
    input.focus();
    let over = false;
    const done = async (save: boolean) => {
      if (over) return;
      over = true;
      const name = input.value.trim();
      if (save && name) {
        try { this.labels = await api.addLabel(this.rec.dataset, name); this.curLabel = name; }
        catch (err) { this.flash(`Not saved: ${(err as Error).message}`); }
      }
      this.renderChips(); this.invalidate();
    };
    input.addEventListener("keydown", (e) => {
      e.stopPropagation();
      if (e.key === "Enter") done(true);
      if (e.key === "Escape") done(false);
    });
    input.addEventListener("blur", () => done(true)); // on a phone, tapping elsewhere is how you finish typing
  }

  // ------------------------------------------------------------ geometry

  private get W() { return this.main.clientWidth; }
  private get H() { return this.main.clientHeight; }
  private sources(): string[] {
    const s = new Set<string>([this.user]);
    for (const e of this.events.values()) if (!e.deleted) s.add(e.source);
    return [this.user, ...[...s].filter((x) => x !== this.user).sort()];
  }
  private plotH() { return Math.max(60, this.H - AXIS_H - this.sources().length * LANE_H); }
  private xOf(s: number) { return ((s - this.v0) / (this.v1 - this.v0)) * this.W; }
  private sOf(x: number) { return this.v0 + (x / this.W) * (this.v1 - this.v0); }
  private sOfNs(ns: number) { return ns / this.nsPerSample; }
  private nsOfS(s: number) { return Math.round(Math.round(s) * this.nsPerSample); }
  private laneAt(y: number): string | null {
    const top = this.plotH() + AXIS_H;
    if (y < top) return null;
    return this.sources()[Math.floor((y - top) / LANE_H)] ?? null;
  }
  private color(label: string) { return this.labels.find((l) => l.name === label)?.color ?? "#888"; }

  setView(a: number, b: number) {
    let span = Math.max(MIN_SPAN, Math.min(b - a, this.rec.n_samples));
    let lo = a + (b - a - span) / 2;
    lo = Math.max(0, Math.min(lo, this.rec.n_samples - span));
    this.v0 = lo;
    this.v1 = lo + span;
    this.keepPlace();
    this.invalidate();
  }
  private zoomAt(s: number, factor: number) {
    this.setView(s - (s - this.v0) * factor, s + (this.v1 - s) * factor);
  }
  private zoomTo(e: Ev) {
    const a = this.sOfNs(e.start_ns), b = this.sOfNs(e.end_ns), pad = (b - a) * 0.25 + 10;
    this.setView(a - pad, b + pad);
  }

  // ------------------------------------------------------------ drawing

  invalidate() {
    this.dirty = true;
    if (!this.raf) this.raf = requestAnimationFrame(() => { this.raf = 0; if (this.dirty) this.draw(); });
  }

  private fit(c: HTMLCanvasElement) {
    const dpr = devicePixelRatio || 1;
    const w = Math.round(c.clientWidth * dpr), h = Math.round(c.clientHeight * dpr);
    if (c.width !== w || c.height !== h) { c.width = w; c.height = h; }
    const g = c.getContext("2d")!;
    g.setTransform(dpr, 0, 0, dpr, 0, 0);
    return g;
  }

  /** Per-pixel-column min/max for every channel over [v0, v1) at width px, from the best tiles on hand. */
  private columns(v0: number, v1: number, px: number, fixed?: number) {
    const c = this.rec.channels.length;
    const lo = new Float32Array(px * c).fill(NaN), hi = new Float32Array(px * c).fill(NaN);
    const spp = (v1 - v0) / px;
    const want = fixed ?? Math.max(0, Math.min(this.rec.levels - 1, Math.floor(Math.log(Math.max(spp, 1)) / Math.log(FANOUT))));
    const state = new Uint8Array(px); // 0 loading, 1 samples, 2 a hole, 3 some averages, 4 only averages
    let sharp = true;
    const T = this.rec.tile;
    const needed = new Set<string>();
    if (fixed === undefined) {
    // request what the view needs at the wanted level, plus one tile either side
    const B = FANOUT ** want;
    const t0 = Math.floor(Math.floor(v0 / B) / T) - 1, t1 = Math.floor(Math.ceil(v1 / B) / T) + 1;
    for (let t = t1; t >= t0; t--) { this.tiles.want(want, t); needed.add(this.tiles.keyOf(want, t)); }
    for (let k = want + 1; k < this.rec.levels; k++) {
      const Bk = FANOUT ** k;
      for (let t = Math.floor(Math.floor(v0 / Bk) / T); t <= Math.floor(Math.ceil(v1 / Bk) / T); t++) {
        needed.add(this.tiles.keyOf(k, t));
      }
    }
    this.tiles.retain(needed);
    }

    for (let x = 0; x < px; x++) {
      const s0 = v0 + x * spp, s1 = s0 + spp;
      let done = false;
      for (let k = want; k < this.rec.levels && !done; k++) {
        const Bk = FANOUT ** k, nb = this.tiles.binsPerLevel[k];
        const b0 = Math.max(0, Math.floor(s0 / Bk)), b1 = Math.min(nb, Math.max(Math.floor(s0 / Bk) + 1, Math.ceil(s1 / Bk)));
        if (b0 >= nb || b1 <= 0) { done = true; break; }
        let ok = true;
        let tileIdx = -1, arr: Float32Array | undefined;
        for (let b = b0; b < b1; b++) {
          const ti = Math.floor(b / T);
          if (ti !== tileIdx) { tileIdx = ti; arr = this.tiles.peek(k, ti); if (k === want && fixed === undefined) this.tiles.want(k, ti); }
          if (!arr) { ok = false; break; }
          const o = b - ti * T;
          if (o * c >= arr.length / (k === 0 ? 1 : 2)) { ok = false; break; } // it grew, and the new tile is on its way
          for (let ch = 0; ch < c; ch++) {
            const a = k === 0 ? arr[o * c + ch] : arr[(o * c + ch) * 2];
            const z = k === 0 ? a : arr[(o * c + ch) * 2 + 1];
            const i = x * c + ch;
            if (a !== a) continue; // a hole
            if (!(lo[i] <= a)) lo[i] = a;
            if (!(hi[i] >= z)) hi[i] = z;
          }
        }
        if (ok) {
          done = true;
          state[x] = lo[x * c] !== lo[x * c] ? 2 : this.vis === c || !hi[x * c + c - 1] ? 1 : lo[x * c + c - 1] ? 4 : 3;
        }
        else {
          for (let ch = 0; ch < c; ch++) { lo[x * c + ch] = NaN; hi[x * c + ch] = NaN; }
          sharp = false;
        }
      }
    }
    return { lo, hi, state, sharp, level: want };
  }

  private draw() {
    const t0 = performance.now();
    this.dirty = false;
    if (!this.rec) return;
    const W = this.W, H = this.H, ph = this.plotH(), c = this.rec.channels.length, vis = this.vis;
    const g = this.fit(this.main);
    g.clearRect(0, 0, W, H);

    const px = Math.max(1, Math.round(W * Math.min(devicePixelRatio || 1, 2)));
    const spp = (this.v1 - this.v0) / px;
    const col = this.columns(this.v0, this.v1, px);

    // y ranges per channel: whole recording from the top tile, or the visible columns when autoscaling
    const top = this.tiles.peek(this.rec.levels - 1, 0);
    const clo = Array(vis).fill(Infinity), chi = Array(vis).fill(-Infinity);
    if (this.autoscale) {
      for (let i = 0; i < col.lo.length; i++) { const ch = i % c; if (ch >= vis) continue; if (col.lo[i] < clo[ch]) clo[ch] = col.lo[i]; if (col.hi[i] > chi[ch]) chi[ch] = col.hi[i]; }
    } else if (top) {
      const lvl0 = this.rec.levels === 1;
      for (let i = 0; i < top.length; i++) {
        const v = top[i], ch = lvl0 ? i % c : Math.floor(i / 2) % c;
        if (ch >= vis) continue;
        if ((lvl0 || i % 2 === 0) && v < clo[ch]) clo[ch] = v;
        if ((lvl0 || i % 2 === 1) && v > chi[ch]) chi[ch] = v;
      }
    }
    if (clo.every(isFinite) && chi.every(isFinite)) {
      this.chLo = clo.map((v, i) => v - ((chi[i] - v) * 0.04 || 1));
      this.chHi = chi.map((v, i) => v + ((v - clo[i]) * 0.04 || 1));
      this.yLo = Math.min(...this.chLo); this.yHi = Math.max(...this.chHi);
    }
    const bandH = this.stacked ? ph / vis : ph;
    const yOf = (v: number, ch: number) => {
      const lo = this.stacked ? this.chLo[ch] ?? this.yLo : this.yLo, hi = this.stacked ? this.chHi[ch] ?? this.yHi : this.yHi;
      const base = this.stacked ? (ch + 1) * bandH : ph;
      return base - ((v - lo) / (hi - lo)) * (bandH - 4) - 2;
    };

    // holes are hatched, and stretches of averages get a tint, so neither passes for a still hand
    this.hatch ??= hatch(g, this.colors.hole);
    const kx = W / px;
    for (let x = 0; x < px;) {
      const s = col.state[x], x0 = x;
      while (x < px && col.state[x] === s) x++;
      if (s === 2) { g.fillStyle = this.hatch!; g.fillRect(x0 * kx, 0, Math.max(1, (x - x0) * kx), ph); }
      if (s === 4) { g.fillStyle = this.colors.avg; g.fillRect(x0 * kx, 0, (x - x0) * kx, ph); }
    }

    // my events as bands behind the signal
    for (const e of this.events.values()) {
      if (e.deleted || e.source !== this.user) continue;
      const a = this.xOf(this.sOfNs(e.start_ns)), b = this.xOf(this.sOfNs(e.end_ns));
      if (b < 0 || a > W) continue;
      g.fillStyle = this.color(e.label);
      g.globalAlpha = e.id === this.sel ? 0.2 : 0.1;
      g.fillRect(a, 0, Math.max(1, b - a), ph);
      g.globalAlpha = 0.9;
      g.fillRect(a, 0, 1, ph); g.fillRect(b - 1, 0, 1, ph);
      g.globalAlpha = 1;
    }
    if (this.mode.kind === "create") {
      const a = this.xOf(Math.min(this.mode.s0, this.mode.s1)), b = this.xOf(Math.max(this.mode.s0, this.mode.s1));
      g.fillStyle = this.color(this.curLabel); g.globalAlpha = 0.25; g.fillRect(a, 0, b - a, ph); g.globalAlpha = 1;
    }

    // signal
    if (spp < 1.5 && this.tilesCover0()) {
      // few enough samples: draw the samples themselves
      const T = this.rec.tile;
      for (let ch = 0; ch < vis; ch++) {
        g.strokeStyle = this.colors[`c${ch % 6}`]; g.lineWidth = 1.25; g.beginPath();
        let first = true;
        for (let s = Math.max(0, Math.floor(this.v0) - 1); s <= Math.min(this.rec.n_samples - 1, Math.ceil(this.v1) + 1); s++) {
          const arr = this.tiles.peek(0, Math.floor(s / T));
          if (!arr) { first = true; continue; }
          const v = arr[(s % T) * c + ch], x = this.xOf(s), y = yOf(v, ch);
          if (v !== v) { first = true; continue; }
          if (first) { g.moveTo(x, y); first = false; } else g.lineTo(x, y);
        }
        g.stroke();
        if (spp < 0.15) { // dots once samples are far apart
          g.fillStyle = this.colors[`c${ch % 6}`];
          for (let s = Math.max(0, Math.floor(this.v0)); s <= Math.min(this.rec.n_samples - 1, Math.ceil(this.v1)); s++) {
            const arr = this.tiles.peek(0, Math.floor(s / T)); if (!arr || (vis < c && arr[(s % T) * c + vis])) continue; // no dot on an average
            g.fillRect(this.xOf(s) - 1.5, yOf(arr[(s % T) * c + ch], ch) - 1.5, 3, 3);
          }
        }
      }
    } else {
      for (let ch = 0; ch < vis; ch++) {
        g.fillStyle = this.colors[`c${ch % 6}`];
        g.globalAlpha = vis > 3 ? 0.75 : 0.9;
        let pLo = NaN, pHi = NaN;
        for (let x = 0; x < px; x++) {
          let a = col.lo[x * c + ch], b = col.hi[x * c + ch];
          if (a !== a) { pLo = pHi = NaN; continue; }
          // join to the previous column so the trace has no gaps
          if (pHi === pHi) { if (pHi < a) a = pHi; if (pLo > b) b = pLo; }
          const y1 = yOf(b, ch), y2 = yOf(a, ch);
          g.fillRect(x * kx, y1, Math.max(kx, 1), Math.max(1, y2 - y1));
          pLo = col.lo[x * c + ch]; pHi = col.hi[x * c + ch];
        }
        g.globalAlpha = 1;
      }
    }

    // channel names (and band rules when stacked)
    g.font = "11px ui-monospace, SFMono-Regular, Menlo, monospace";
    g.textBaseline = "top";
    this.rec.channels.slice(0, vis).forEach((name, ch) => {
      const y = this.stacked ? ch * bandH : 0;
      if (this.stacked && ch) { g.fillStyle = this.colors.rule; g.fillRect(0, y, W, 1); }
      g.fillStyle = this.colors[`c${ch % 6}`];
      g.fillText(name, this.stacked ? 6 : 6 + ch * 28, y + 4);
    });

    // what the height means, unless the channels each have a scale of their own
    if (!this.stacked && this.yHi > this.yLo) {
      const st = heightStep((this.yHi - this.yLo) / Math.max(2, ph / 70)), dp = Math.max(0, Math.ceil(-Math.log10(st) - 1e-9));
      g.textAlign = "right"; g.textBaseline = "bottom";
      for (let i = Math.ceil(this.yLo / st); i * st < this.yHi; i++) {
        const y = yOf(i * st, 0);
        if (y < 30) continue;
        g.fillStyle = this.colors.grid; g.fillRect(0, y, W, 1);
        g.fillStyle = this.colors.faint; g.fillText((i * st).toFixed(dp).replace("-", "\u2212"), W - 4, y);
      }
      g.textAlign = "left";
    }

    // time axis
    g.fillStyle = this.colors.rule; g.fillRect(0, ph, W, 1);
    g.font = "11px ui-monospace, SFMono-Regular, Menlo, monospace";
    g.textBaseline = "top";
    const secs = (this.v1 - this.v0) / this.rate;
    const step = niceStep(secs / Math.max(1, W / 110));
    const first = Math.ceil((this.v0 / this.rate + this.dayStart) / step) * step - this.dayStart;
    for (let t = first; t <= this.v1 / this.rate; t += step) {
      const x = this.xOf(t * this.rate);
      g.fillStyle = this.colors.grid; g.fillRect(x, 0, 1, ph);
      g.fillStyle = this.colors.faint; g.fillText(this.fmtTime(t, step), x + 3, ph + 5);
    }

    // lanes, one per source; yours first
    const srcs = this.sources();
    const laneName = (src: string) => src === this.user ? `${src} (you)` : src;
    const laneFont = (src: string) => (src === this.user ? "600 " : "") + "11px system-ui, sans-serif";
    const laneW = (src: string) => { const f = g.font; g.font = laneFont(src); const w = g.measureText(laneName(src)).width + 16; g.font = f; return w; };
    srcs.forEach((src, i) => {
      const y = ph + AXIS_H + i * LANE_H;
      g.fillStyle = this.colors.rule; g.fillRect(0, y, W, 1);
      const seen: [Ev, number, number][] = [];
      for (const e of this.events.values()) {
        if (e.deleted || e.source !== src) continue;
        const a = this.xOf(this.sOfNs(e.start_ns)), b = this.xOf(this.sOfNs(e.end_ns));
        if (b >= 0 && a <= W) seen.push([e, a, b]);
      }
      const tall = src === this.user ? new Map<string, number>() : crowded(seen);
      seen.sort((p, q) => (q[2] - q[1]) - (p[2] - p[1]));       // short ones on top, and in full color, so they are not lost from afar
      for (const [e, a, b] of seen) {
        const h = (LANE_H - 8) * (tall.get(e.id) ?? 1);
        g.fillStyle = this.color(e.label);
        g.globalAlpha = src === this.user || b - a < SHORT ? 0.9 : 0.45;
        g.fillRect(a, y + LANE_H - 4 - h, Math.max(2, b - a), h);
        g.globalAlpha = 1;
        const la = Math.max(a, 0) + 5, room = Math.min(b, W) - la - 4;
        if (room > 24) {
          g.font = "11px system-ui, sans-serif"; g.textBaseline = "middle"; g.fillStyle = src === this.user ? "#fff" : this.colors.ink;
          // the lane's own name sits at the left edge
          const x = la < laneW(src) ? laneW(src) : la, text = clip(g, e.label, Math.min(b, W) - x - 4);
          if (text) g.fillText(text, x, y + LANE_H / 2);
          g.textBaseline = "top";
        }
        if (e.id === this.sel) {
          g.strokeStyle = this.colors.sel; g.lineWidth = 2;
          g.strokeRect(a - 1, y + 3, Math.max(2, b - a) + 2, LANE_H - 6);
        }
      }
      const name = laneName(src);
      g.font = laneFont(src);
      g.textBaseline = "middle";
      g.fillStyle = this.colors.paper; g.globalAlpha = 0.85;
      g.fillRect(2, y + 5, g.measureText(name).width + 8, LANE_H - 10);
      g.globalAlpha = 1;
      g.fillStyle = src === this.user ? this.colors.ink : this.colors.faint;
      g.fillText(name, 6, y + LANE_H / 2);
      g.textBaseline = "top";
    });

    this.drawOverview();

    const ms = performance.now() - t0;
    this.stats.frames.push(ms);
    if (this.stats.frames.length > 60) this.stats.frames.shift();
    if (!this.stats.firstFrame && top) this.stats.firstFrame = performance.now() - this.stats.opened;
    if (!this.stats.sharp && col.sharp && top) this.stats.sharp = performance.now() - this.stats.opened;
    (window as any).__labelStats = { ...this.stats, level: col.level, pending: this.tiles.pending };
    this.renderStatus(col.level, col.sharp);
  }

  private tilesCover0() {
    const T = this.rec.tile;
    for (let t = Math.floor(Math.max(0, this.v0 - 1) / T); t <= Math.floor(Math.min(this.rec.n_samples - 1, this.v1 + 1) / T); t++) {
      if (!this.tiles.get(0, t)) return false;
    }
    return true;
  }

  private drawOverview() {
    const o = this.overview, g = this.fit(o), W = o.clientWidth, H = o.clientHeight, c = this.rec.channels.length;
    g.clearRect(0, 0, W, H);
    // the coarsest level can be a lot coarser than the strip is wide; the one below it is eight tiles at most
    const top = this.rec.levels - 1, level = top && this.tiles.binsPerLevel[top] < W ? top - 1 : top;
    for (let i = 0; i * this.rec.tile < this.tiles.binsPerLevel[level]; i++) this.tiles.get(level, i);
    const col = this.columns(0, this.rec.n_samples, Math.max(1, Math.round(W)), level);
    const range = Array.from({ length: c }, () => [Infinity, -Infinity]);       // its own, whatever the height below is fitted to
    for (let i = 0; i < col.lo.length; i++) { const r = range[i % c]; if (col.lo[i] < r[0]) r[0] = col.lo[i]; if (col.hi[i] > r[1]) r[1] = col.hi[i]; }
    const all = range.slice(0, this.vis), least = Math.min(...all.map((r) => r[0])), most = Math.max(...all.map((r) => r[1]));
    const yOf = (v: number, ch: number) => {
      const [lo, hi] = this.stacked ? range[ch] : [least, most];
      return (H - 8) - ((v - lo) / (hi - lo || 1)) * (H - 12);
    };
    for (let x = 0; x < W; x++) if (col.state[x] === 2) { g.fillStyle = this.hatch!; g.fillRect(x, 0, 1, H); }
    for (let ch = 0; ch < this.vis; ch++) {
      g.fillStyle = this.colors[`c${ch % 6}`]; g.globalAlpha = 0.55;
      for (let x = 0; x < W; x++) {
        const a = col.lo[x * c + ch], b = col.hi[x * c + ch];
        if (a !== a) continue;
        g.fillRect(x, yOf(b, ch), 1, Math.max(1, yOf(a, ch) - yOf(b, ch)));
      }
    }
    g.globalAlpha = 1;
    const sx = (s: number) => (s / this.rec.n_samples) * W;
    for (const e of this.events.values()) {
      if (e.deleted) continue;
      g.fillStyle = this.color(e.label);
      g.globalAlpha = e.source === this.user ? 1 : 0.5;
      const a = sx(this.sOfNs(e.start_ns)), b = sx(this.sOfNs(e.end_ns));
      g.fillRect(a, e.source === this.user ? H - 4 : H - 7, Math.max(2, b - a), 3);
    }
    g.globalAlpha = 1;
    const a = sx(this.v0), b = sx(this.v1);
    g.strokeStyle = this.colors.accent; g.lineWidth = 1.5;
    g.strokeRect(a + 0.75, 0.75, Math.max(3, b - a) - 1.5, H - 1.5);
  }

  private fmtTime(t: number, step: number) {
    if (this.rec.clock === "wall") {
      return this.clock({ hour: "numeric", minute: "2-digit", second: step < 60 ? "2-digit" : undefined,
        fractionalSecondDigits: step >= 1 ? undefined : step < 0.1 ? 2 : 1 } as Intl.DateTimeFormatOptions).format(this.rec.start_ns / 1e6 + t * 1000 + 0.01);
    }
    return fmtClock(t, step);
  }

  /** Buttons that would do nothing are off; on a phone they are not there. */
  private renderTools() {
    const sel = this.sel ? this.events.get(this.sel) : null, mine = sel?.source === this.user;
    const set = (a: string, off: boolean, on = false) => {
      const b = this.root.querySelector<HTMLButtonElement>(`[data-act="${a}"]`)!;
      if (b.disabled !== off) b.disabled = off;
      b.classList.toggle("on", on);
    };
    set("draw", false, this.drawMode);
    set("tall", false, this.autoscale);
    set("copy", !sel || mine); set("copyvis", !sel || mine); set("del", !mine);
    set("undo", !this.undoStack.length); set("redo", !this.redoStack.length);
    set("fit", this.v0 <= 0 && this.v1 >= this.rec.n_samples);
  }

  private renderStatus(level: number, sharp: boolean) {
    this.renderTools();
    const span = (this.v1 - this.v0) / this.rate;
    const sel = this.sel ? this.events.get(this.sel) : null;
    const selTxt = sel ? ` · selected ${sel.source}: ${sel.label} ${fmtDur((sel.end_ns - sel.start_ns) / 1e9)}` : "";
    const save = this.saving ? "saving…" : "saved";
    const st = this.showStats
      ? ` · level ${level}${sharp ? "" : " (loading)"} · first frame ${this.stats.firstFrame.toFixed(0)} ms · sharp ${this.stats.sharp.toFixed(0)} ms · frame ${avg(this.stats.frames).toFixed(1)} ms`
      : "";
    this.status.textContent = `view ${fmtDur(span)} · ${this.curLabel ? `label ${this.curLabel}` : "no labels yet"}${this.drawMode ? " · drag to draw" : ""}${this.stacked ? " · stacked" : ""}${selTxt} · ${save}${st}`;
  }

  // ------------------------------------------------------------ pointer

  private hitEvent(x: number, y: number, tol = 6): { ev: Ev; part: "body" | "start" | "end" } | null {
    const lane = this.laneAt(y);
    const inPlot = y < this.plotH();
    let best: { ev: Ev; part: "body" | "start" | "end"; d: number } | null = null;
    for (const e of this.events.values()) {
      if (e.deleted) continue;
      if (inPlot ? e.source !== this.user : lane !== e.source) continue;
      const a = this.xOf(this.sOfNs(e.start_ns)), b = this.xOf(this.sOfNs(e.end_ns));
      if (x < a - tol || x > b + tol) continue;
      const mine = e.source === this.user;
      let part: "body" | "start" | "end" = "body", d = 0;
      if (mine && Math.abs(x - a) <= tol && Math.abs(x - a) <= Math.abs(x - b)) { part = "start"; d = Math.abs(x - a); }
      else if (mine && Math.abs(x - b) <= tol) { part = "end"; d = Math.abs(x - b); }
      else if (x < a || x > b) continue;
      else d = tol + 1;
      if (!best || d < best.d) best = { ev: e, part, d };
    }
    return best;
  }

  private down(e: PointerEvent) {
    this.main.setPointerCapture(e.pointerId);
    this.pointers.set(e.pointerId, { x: e.offsetX, y: e.offsetY });
    if (this.pointers.size === 2) {
      const [p, q] = [...this.pointers.values()];
      this.mode = { kind: "pinch" };
      this.pinch0 = { d: Math.abs(p.x - q.x) || 1, mid: (p.x + q.x) / 2, v0: this.v0, v1: this.v1 };
      return;
    }
    const x = e.offsetX, y = e.offsetY;
    const tol = e.pointerType === "touch" ? 14 : 6;
    const hit = this.hitEvent(x, y, tol);
    const lane = this.laneAt(y);
    // With a finger, a label that fills the screen must not come along when you only want to move on: tap it first,
    // then pull its edges, or drag it in its own lane.
    const held = e.pointerType !== "touch" || (hit?.ev.id === this.sel && (hit?.part !== "body" || lane !== null)) || (lane === this.user && hit?.part === "body");
    if (hit && hit.ev.source === this.user && held && !(this.drawMode && lane === null && hit.part === "body")) {
      this.sel = hit.ev.id;
      if (hit.part === "body") this.mode = { kind: "move", id: hit.ev.id, x0: x, s0: this.sOfNs(hit.ev.start_ns), s1: this.sOfNs(hit.ev.end_ns), moved: false };
      else this.mode = { kind: "resize", id: hit.ev.id, edge: hit.part };
      this.stash = { label: hit.ev.label, start_ns: hit.ev.start_ns, end_ns: hit.ev.end_ns };
    } else if ((!hit && (e.shiftKey || lane === this.user)) || (this.drawMode && lane === null)) {
      const s = this.sOf(x);
      this.mode = { kind: "create", x0: x, s0: s, s1: s };
    } else {
      this.mode = { kind: "pan", x0: x, v0: this.v0, moved: false, tapEv: hit?.ev ?? null };
    }
    this.invalidate();
  }
  private stash: Fields | null = null;

  private move(e: PointerEvent) {
    if (!this.pointers.has(e.pointerId)) {
      this.main.style.cursor = this.cursorFor(e.offsetX, e.offsetY, e.shiftKey);
      return;
    }
    this.pointers.set(e.pointerId, { x: e.offsetX, y: e.offsetY });
    const m = this.mode, x = e.offsetX;
    const sppx = (this.v1 - this.v0) / this.W;
    if (m.kind === "pinch" && this.pinch0 && this.pointers.size === 2) {
      const [p, q] = [...this.pointers.values()];
      const d = Math.abs(p.x - q.x) || 1, mid = (p.x + q.x) / 2;
      const span0 = this.pinch0.v1 - this.pinch0.v0, span = span0 * (this.pinch0.d / d);
      const anchor = this.pinch0.v0 + (this.pinch0.mid / this.W) * span0;
      const a = anchor - (mid / this.W) * span;
      this.setView(a, a + span);
    } else if (m.kind === "pan") {
      if (Math.abs(x - m.x0) > 3) m.moved = true;
      const span = this.v1 - this.v0, a = m.v0 - (x - m.x0) * sppx;
      this.setView(a, a + span);
    } else if (m.kind === "create") {
      m.s1 = this.sOf(x); this.invalidate();
    } else if (m.kind === "move") {
      const ev = this.events.get(m.id)!;
      if (Math.abs(x - m.x0) > 3) m.moved = true;
      if (!m.moved) return;
      const w = m.s1 - m.s0;
      let a = Math.round(m.s0 + (x - m.x0) * sppx);
      a = Math.max(0, Math.min(a, this.rec.n_samples - Math.round(w)));
      ev.start_ns = this.nsOfS(a); ev.end_ns = this.nsOfS(a + Math.round(w));
      this.invalidate();
    } else if (m.kind === "resize") {
      const ev = this.events.get(m.id)!;
      const s = Math.max(0, Math.min(this.rec.n_samples, Math.round(this.sOf(x))));
      if (m.edge === "start") ev.start_ns = Math.min(this.nsOfS(s), ev.end_ns - this.nsOfS(1));
      else ev.end_ns = Math.max(this.nsOfS(s), ev.start_ns + this.nsOfS(1));
      this.invalidate();
    }
  }

  private cursorFor(x: number, y: number, shift: boolean) {
    const hit = this.hitEvent(x, y);
    if (this.drawMode && y < this.plotH() && hit?.part !== "start" && hit?.part !== "end") return "crosshair";
    if (hit && hit.ev.source === this.user) return hit.part === "body" ? "move" : "ew-resize";
    if (hit) return "pointer";
    if (shift || this.drawMode || this.laneAt(y) === this.user) return "crosshair";
    return "grab";
  }

  private up(e: PointerEvent, cancel = false) {
    this.pointers.delete(e.pointerId);
    const m = this.mode;
    if (m.kind === "pinch") { if (this.pointers.size === 0) this.mode = { kind: "idle" }; return; }
    this.mode = { kind: "idle" };
    if (cancel) {
      if ((m.kind === "move" || m.kind === "resize") && this.stash) {
        const ev = this.events.get(m.id);
        if (ev) { ev.start_ns = this.stash.start_ns; ev.end_ns = this.stash.end_ns; }
      }
      this.invalidate(); return;
    }
    if (m.kind === "pan" && !m.moved) {
      this.sel = m.tapEv ? m.tapEv.id : null;
    } else if (m.kind === "create") {
      const a = Math.round(Math.max(0, Math.min(m.s0, m.s1))), b = Math.round(Math.min(this.rec.n_samples, Math.max(m.s0, m.s1)));
      if (this.xOf(b) - this.xOf(a) >= 4 && b > a) this.createEvent(a, b);
    } else if ((m.kind === "move" && m.moved) || m.kind === "resize") {
      const ev = this.events.get(m.id)!;
      const before = this.stash!;
      const after = { label: ev.label, start_ns: ev.start_ns, end_ns: ev.end_ns };
      if (before.start_ns !== after.start_ns || before.end_ns !== after.end_ns) this.commitUpdate(ev.id, before, after, true);
    }
    this.invalidate();
  }

  private wheel(e: WheelEvent) {
    e.preventDefault();
    const s = this.sOf(e.offsetX);
    if (e.ctrlKey) this.zoomAt(s, Math.exp(e.deltaY * 0.01));
    else if (Math.abs(e.deltaX) > Math.abs(e.deltaY) || e.shiftKey) {
      const d = (e.shiftKey ? e.deltaY : e.deltaX) * ((this.v1 - this.v0) / this.W);
      this.setView(this.v0 + d, this.v1 + d);
    } else this.zoomAt(s, Math.exp(e.deltaY * 0.0025));
  }

  // ------------------------------------------------------------ edits

  private async guard<T>(p: Promise<T>): Promise<T | null> {
    this.saving++; this.saves++; this.invalidate();
    try { return await p; }
    catch (err) {
      if (err instanceof ApiError && err.status === 409) {
        this.flash("Changed in another tab. Reloaded this recording's events.");
        await this.reloadEvents();
      } else {
        this.flash(`Not saved: ${(err as Error).message}`);
        await this.reloadEvents();
      }
      return null;
    } finally { this.saving--; this.saves++; this.invalidate(); }
  }

  private async reloadEvents() {
    const rec = await api.recording(this.rec.id);
    this.events.clear();
    rec.events.forEach((e) => this.events.set(e.id, e));
    this.invalidate();
  }

  private put(e: Ev | null) { if (e) this.events.set(e.id, e); return e; }

  private async createEvent(a: number, b: number) {
    if (!this.curLabel) { this.flash("Add a label first, then draw with it."); this.root.querySelector<HTMLElement>(".chip.add")?.click(); return; }
    const e = this.put(await this.guard(api.create(this.rec.id, { label: this.curLabel, start_ns: this.nsOfS(a), end_ns: this.nsOfS(b) })));
    if (e) { this.sel = e.id; this.pushOp({ t: "create", id: e.id }); }
  }

  private async commitUpdate(id: string, before: Fields, after: Fields, record: boolean) {
    const ev = this.events.get(id);
    if (!ev) return;
    const got = this.put(await this.guard(api.update(id, ev.version, after)));
    if (got && record) this.pushOp({ t: "update", id, before, after });
  }

  private async deleteSel() {
    const ev = this.sel ? this.events.get(this.sel) : null;
    if (!ev || ev.source !== this.user) return;
    if (this.put(await this.guard(api.remove(ev.id, ev.version)))) { this.pushOp({ t: "delete", id: ev.id }); this.sel = null; }
  }

  private async copy(ids: string[]) {
    if (!ids.length) return;
    const got = await this.guard(api.copy(this.rec.id, ids));
    if (got) { got.forEach((e) => this.put(e)); this.pushOp({ t: "copy", ids: got.map((e) => e.id) }); this.flash(`Copied ${got.length} into your layer.`); }
  }

  private pushOp(op: Op) { this.undoStack.push(op); this.redoStack = []; }

  private async undo() {
    const op = this.undoStack.pop(); if (!op) return;
    if ((op.t === "copy" ? op.ids : [op.id]).some((id) => !this.events.has(id))) { this.flash("That event was deleted on another screen."); this.invalidate(); return; }
    const v = (id: string) => this.events.get(id)!.version;
    let ok = true;
    if (op.t === "create") ok = !!this.put(await this.guard(api.remove(op.id, v(op.id))));
    else if (op.t === "delete") ok = !!this.put(await this.guard(api.restore(op.id, v(op.id))));
    else if (op.t === "update") ok = !!this.put(await this.guard(api.update(op.id, v(op.id), op.before)));
    else for (const id of op.ids) ok = !!this.put(await this.guard(api.remove(id, v(id)))) && ok;
    if (ok) this.redoStack.push(op);
    this.invalidate();
  }

  private async redo() {
    const op = this.redoStack.pop(); if (!op) return;
    if ((op.t === "copy" ? op.ids : [op.id]).some((id) => !this.events.has(id))) { this.flash("That event was deleted on another screen."); this.invalidate(); return; }
    const v = (id: string) => this.events.get(id)!.version;
    let ok = true;
    if (op.t === "create") ok = !!this.put(await this.guard(api.restore(op.id, v(op.id))));
    else if (op.t === "delete") ok = !!this.put(await this.guard(api.remove(op.id, v(op.id))));
    else if (op.t === "update") ok = !!this.put(await this.guard(api.update(op.id, v(op.id), op.after)));
    else for (const id of op.ids) ok = !!this.put(await this.guard(api.restore(id, v(id)))) && ok;
    if (ok) this.undoStack.push(op);
    this.invalidate();
  }

  private pickLabel(i: number) {
    const l = this.mine()[i]; if (!l) return;
    this.curLabel = l.name;
    const ev = this.sel ? this.events.get(this.sel) : null;
    if (ev && ev.source === this.user && ev.label !== l.name) {
      const before = { label: ev.label, start_ns: ev.start_ns, end_ns: ev.end_ns };
      this.commitUpdate(ev.id, before, { ...before, label: l.name }, true);
    }
    this.renderChips(); this.invalidate();
  }

  private visibleOf(source: string) {
    const a = this.nsOfS(this.v0), b = this.nsOfS(this.v1);
    return [...this.events.values()].filter((e) => !e.deleted && e.source === source && e.end_ns > a && e.start_ns < b);
  }

  private step(dir: 1 | -1) {
    const all = [...this.events.values()].filter((e) => !e.deleted).sort((p, q) => p.start_ns - q.start_ns || p.source.localeCompare(q.source));
    if (!all.length) return;
    const cur = this.sel ? all.findIndex((e) => e.id === this.sel) : -1;
    let i: number;
    if (cur >= 0) i = cur + dir;
    else {
      const mid = this.nsOfS((this.v0 + this.v1) / 2);
      i = dir > 0 ? all.findIndex((e) => e.start_ns > mid) : findLastIndex(all, (e) => e.start_ns < mid);
    }
    const e = all[i]; if (!e) return;
    this.sel = e.id; this.zoomTo(e);
  }

  private act(a: string) {
    const ev = this.sel ? this.events.get(this.sel) : null;
    switch (a) {
      case "back": this.hooks.back(); break;
      case "prev": case "next": {
        const id = this.hooks.neighbor(a === "next" ? 1 : -1);
        if (id) location.hash = `#/r/${id}`; else this.flash(a === "next" ? "Last recording." : "First recording.");
        break;
      }
      case "help": this.help.hidden = !this.help.hidden; break;
      case "draw":
        if (!this.curLabel && !this.drawMode) { this.flash("Add a label first, then draw with it."); this.root.querySelector<HTMLElement>(".chip.add")?.click(); break; }
        this.drawMode = !this.drawMode; break;
      case "copy": if (ev && ev.source !== this.user) this.copy([ev.id]); break;
      case "copyvis": this.copy(this.visibleOf(ev && ev.source !== this.user ? ev.source : this.sources().find((s) => s !== this.user) ?? "").map((e) => e.id)); break;
      case "del": this.deleteSel(); break;
      case "undo": this.undo(); break;
      case "redo": this.redo(); break;
      case "tall": this.autoscale = !this.autoscale; remember("tall", this.autoscale ? "1" : "0"); break;
      case "fit": this.setView(0, this.rec.n_samples); break;
    }
    this.invalidate();
  }

  private onKey(e: KeyboardEvent) {
    if ((e.target as HTMLElement)?.tagName === "INPUT") return;
    const span = this.v1 - this.v0, mid = (this.v0 + this.v1) / 2, mod = e.metaKey || e.ctrlKey;
    const k = e.key;
    if (mod && k.toLowerCase() === "z") { e.preventDefault(); e.shiftKey ? this.redo() : this.undo(); return; }
    if (mod) return;
    let handled = true;
    if (k === "ArrowLeft") this.setView(this.v0 - span * (e.shiftKey ? 1 : 0.2), this.v1 - span * (e.shiftKey ? 1 : 0.2));
    else if (k === "ArrowRight") this.setView(this.v0 + span * (e.shiftKey ? 1 : 0.2), this.v1 + span * (e.shiftKey ? 1 : 0.2));
    else if (k === "[") this.setView(this.v0 - span, this.v1 - span);
    else if (k === "]") this.setView(this.v0 + span, this.v1 + span);
    else if (k === "=" || k === "+" || k === "ArrowUp") this.zoomAt(mid, 0.5);
    else if (k === "-" || k === "_" || k === "ArrowDown") this.zoomAt(mid, 2);
    else if (k === "0" || k === "f") this.setView(0, this.rec.n_samples);
    else if (k >= "1" && k <= "9") this.pickLabel(Number(k) - 1);
    else if (k === "n") this.createEvent(Math.round(mid - span / 8), Math.round(mid + span / 8));
    else if (k === "Delete" || k === "Backspace" || k === "x") this.deleteSel();
    else if (k === "c") this.act("copy");
    else if (k === "C") this.act("copyvis");
    else if (k === "Tab") this.step(e.shiftKey ? -1 : 1);
    else if (k === "z" || k === "Enter") { const ev = this.sel && this.events.get(this.sel); if (ev) this.zoomTo(ev); }
    else if (k === "u") this.undo();
    else if (k === "U") this.redo();
    else if (k === "j") this.act("next");
    else if (k === "k") this.act("prev");
    else if (k === "a") this.act("tall");
    else if (k === "l") this.stacked = !this.stacked;
    else if (k === "d") this.act("draw");
    else if (k === "s") this.showStats = !this.showStats;
    else if (k === "?") this.act("help");
    else if (k === "Escape") { if (!this.help.hidden) this.help.hidden = true; else if (this.sel) this.sel = null; else this.hooks.back(); }
    else handled = false;
    if (handled) { e.preventDefault(); this.invalidate(); }
  }

  private flash(msg: string) {
    this.toast.textContent = msg; this.toast.hidden = false;
    clearTimeout((this as any)._tt);
    (this as any)._tt = setTimeout(() => (this.toast.hidden = true), 3500);
  }
}

const HELP = `<h3>Keys</h3><dl>
<dt>drag, scroll</dt><dd>pan; scroll or pinch zooms at the cursor</dd>
<dt>Shift drag, or drag in your lane</dt><dd>draw an event with the current label</dd>
<dt>drag an event or its edge</dt><dd>move it or resize it (yours only)</dd>
<dt>← → &nbsp; Shift ← →</dt><dd>pan a fifth, a full view</dd>
<dt>[ ]</dt><dd>page back, forward</dd>
<dt>+ − &nbsp; 0</dt><dd>zoom in, out, whole recording</dd>
<dt>Tab &nbsp; Shift Tab</dt><dd>next, previous event (any layer), zoomed to fit</dd>
<dt>1 to 9</dt><dd>pick label; relabels the selected event</dd>
<dt>n</dt><dd>new event in the middle quarter of the view</dd>
<dt>x &nbsp; Delete</dt><dd>delete selected</dd>
<dt>c &nbsp; C</dt><dd>copy selected into your layer; copy every visible event of that layer</dd>
<dt>u &nbsp; U</dt><dd>undo, redo (also ⌘Z, ⇧⌘Z)</dd>
<dt>j &nbsp; k</dt><dd>next, previous recording</dd>
<dt>a &nbsp; l</dt><dd>fit the height to what is on screen; stack channels in their own bands or overlay them</dd>
<dt>d &nbsp; s</dt><dd>draw by dragging, also with a finger; speed readout</dd>
<dt>Esc</dt><dd>deselect, then back to the list</dd></dl>`;

/** As much of a word as fits, or nothing when that says nothing. */
function clip(g: CanvasRenderingContext2D, s: string, room: number) {
  if (g.measureText(s).width <= room) return s;
  while (s.length > 2 && g.measureText(s + "…").width > room) s = s.slice(0, -1);
  return s.length > 2 ? s.trimEnd() + "…" : "";
}

/** Slanted lines, the usual sign for "nothing here". */
function hatch(g: CanvasRenderingContext2D, color: string) {
  const c = document.createElement("canvas"), k = 8;
  c.width = c.height = k;
  const p = c.getContext("2d")!;
  p.strokeStyle = color; p.lineWidth = 1.5;
  p.beginPath();
  for (const d of [-k, 0, k]) { p.moveTo(d, k); p.lineTo(d + k, 0); }
  p.stroke();
  return g.createPattern(c, "repeat");
}

function heightStep(raw: number) {
  const p = 10 ** Math.floor(Math.log10(raw));
  return [1, 2, 5, 10].map((m) => m * p).find((s) => s >= raw * (1 - 1e-9)) ?? 10 * p;
}

/** Small conveniences for this browser only; it may refuse to keep them. */
function recall(k: string) { try { return localStorage.getItem("label." + k); } catch { return null; } }
function remember(k: string, v: string) { try { localStorage.setItem("label." + k, v); } catch { /* no storage */ } }

function niceStep(raw: number) {
  const steps = [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400];
  return steps.find((s) => s >= raw) ?? 86400;
}
function fmtClock(t: number, step: number) {
  const h = Math.floor(t / 3600), m = Math.floor((t % 3600) / 60), s = t % 60;
  const ss = step < 1 ? s.toFixed(step < 0.1 ? 2 : 1).padStart(step < 0.1 ? 5 : 4, "0") : String(Math.floor(s)).padStart(2, "0");
  return `${h}:${String(m).padStart(2, "0")}:${ss}`;
}
export function fmtDur(sec: number) {
  if (sec < 1) return `${(sec * 1000).toFixed(0)} ms`;
  if (sec < 60) return `${sec.toFixed(sec < 10 ? 1 : 0)} s`;
  if (sec < 3600) return `${Math.floor(sec / 60)} min ${Math.round(sec % 60)} s`;
  return `${Math.floor(sec / 3600)} h ${Math.round((sec % 3600) / 60)} min`;
}
function avg(xs: number[]) { return xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : 0; }
function findLastIndex<T>(xs: T[], f: (x: T) => boolean) { for (let i = xs.length - 1; i >= 0; i--) if (f(xs[i])) return i; return -1; }
export function esc(s: string) { return s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!)); }

const SHORT = 6; // px

/** Short pieces that run together on screen would look like one long one. Each run gets a height instead: the share of
 *  the run its pieces really cover. A piece by itself is not in here and keeps the full height. */
function crowded(seen: [Ev, number, number][]) {
  const out = new Map<string, number>(), runs = new Map<string, [Ev, number, number][]>();
  const close = (run: [Ev, number, number][]) => {
    if (run.length < 2) return;
    const wide = Math.max(1, run[run.length - 1][2] - run[0][1]), there = run.reduce((n, [, a, b]) => n + b - a, 0);
    for (const [e] of run) out.set(e.id, Math.min(1, Math.max(0.2, there / wide)));
  };
  for (const p of seen.filter(([, a, b]) => b - a < SHORT).sort((p, q) => p[1] - q[1])) {
    const run = runs.get(p[0].label), last = run?.[run.length - 1];
    if (run && last && p[1] - Math.max(last[2], last[1] + 2) < 1) run.push(p);
    else { if (run) close(run); runs.set(p[0].label, [p]); }
  }
  runs.forEach(close);
  return out;
}
