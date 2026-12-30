// Fetches and caches fixed-size tiles of one recording's min/max pyramid.
// Level 0 tiles hold raw samples, shape (m, c). Level k >= 1 tiles hold bins, shape (m, c, 2).

export const FANOUT = 8;
const MAX_TILES = 3000;
const MAX_INFLIGHT = 6;

export class Tiles {
  private cache = new Map<string, Float32Array>();
  private inflight = new Set<string>();
  private queue: string[] = [];
  private failed = new Map<string, number>(); // key -> time it may be retried
  private stale = new Set<string>(); // shown until the new one is here
  binsPerLevel: number[] = [];

  constructor(
    readonly recId: string, private n: number, readonly channels: number,
    private levels: number, readonly tileSize: number, private rev: number, private onLoad: () => void,
  ) { this.count(); }

  private count() { this.binsPerLevel = Array.from({ length: this.levels }, (_, k) => Math.ceil(this.n / FANOUT ** k)); }

  private full(level: number, index: number, n = this.n) { return (index + 1) * this.tileSize * FANOUT ** level <= n; }

  /** The recording got longer, or (rev) holes in it were filled. */
  grow(n: number, levels: number, rev: number) {
    for (const k of [...this.cache.keys(), ...this.inflight]) {
      const [level, index] = k.split(":").map(Number);
      if (rev !== this.rev || !this.full(level, index)) this.stale.add(k);
    }
    this.n = n; this.levels = levels; this.rev = rev;
    this.count();
  }

  private key(level: number, index: number) { return `${level}:${index}`; }

  /** The tile if cached. A missing tile is queued, newest requests first. */
  get(level: number, index: number): Float32Array | undefined {
    const k = this.key(level, index);
    const t = this.cache.get(k);
    if (t) { this.cache.delete(k); this.cache.set(k, t); }
    if (!t || this.stale.has(k)) this.want(level, index);
    return t;
  }

  peek(level: number, index: number): Float32Array | undefined {
    return this.cache.get(this.key(level, index));
  }

  want(level: number, index: number) {
    if (level < 0 || level >= this.levels || index < 0) return;
    if (index * this.tileSize >= this.binsPerLevel[level]) return;
    const k = this.key(level, index);
    if ((this.cache.has(k) && !this.stale.has(k)) || this.inflight.has(k)) return;
    const retryAt = this.failed.get(k);
    if (retryAt !== undefined && performance.now() < retryAt) return;
    const at = this.queue.indexOf(k);
    if (at >= 0) this.queue.splice(at, 1);
    this.queue.push(k);
    this.pump();
  }

  /** Drop queued requests that are no longer on screen. */
  retain(keep: Set<string>) {
    this.queue = this.queue.filter((k) => keep.has(k));
  }

  keyOf(level: number, index: number) { return this.key(level, index); }

  private pump() {
    while (this.inflight.size < MAX_INFLIGHT && this.queue.length) {
      const k = this.queue.pop()!;
      this.inflight.add(k);
      const [level, index] = k.split(":").map(Number);
      this.stale.delete(k); // set again if the recording grows while this is on its way
      const q = [this.full(level, index) ? "" : `n=${this.n}`, this.rev ? `rev=${this.rev}` : ""].filter(Boolean).join("&");
      fetch(`/api/recordings/${this.recId}/tiles/${level}/${index}${q && "?" + q}`)
        .then((r) => (r.ok ? r.arrayBuffer() : Promise.reject(new Error(String(r.status)))))
        .then((buf) => {
          this.cache.set(k, new Float32Array(buf));
          this.failed.delete(k);
          this.evict();
          this.onLoad();
        })
        .catch(() => { if (this.cache.has(k)) this.stale.add(k); this.failed.set(k, performance.now() + 2000); setTimeout(() => this.onLoad(), 2100); })
        .finally(() => { this.inflight.delete(k); this.pump(); });
    }
  }

  /** Drop the least recently used tiles, never the coarsest one (overview and y range need it). */
  private evict() {
    const pinned = this.key(this.levels - 1, 0);
    for (const k of this.cache.keys()) {
      if (this.cache.size <= MAX_TILES) break;
      if (k !== pinned) { this.cache.delete(k); this.stale.delete(k); }
    }
  }

  get pending() { return this.inflight.size + this.queue.length; }
}
