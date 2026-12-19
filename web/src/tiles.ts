// Fetches and caches fixed-size tiles of one recording's min/max pyramid.
// Level 0 tiles hold raw samples, shape (m, c). Level k >= 1 tiles hold bins, shape (m, c, 2).

export const FANOUT = 8;
const MAX_TILES = 3000;
const MAX_INFLIGHT = 6;

export class Tiles {
  private cache = new Map<string, Float32Array>();
  private inflight = new Set<string>();
  private queue: string[] = [];
  private failed = new Set<string>();
  readonly binsPerLevel: number[];

  constructor(
    readonly recId: string, readonly n: number, readonly channels: number,
    readonly levels: number, readonly tileSize: number, private onLoad: () => void,
  ) {
    this.binsPerLevel = Array.from({ length: levels }, (_, k) => Math.ceil(n / FANOUT ** k));
  }

  private key(level: number, index: number) { return `${level}:${index}`; }

  /** The tile if cached. A missing tile is queued, newest requests first. */
  get(level: number, index: number): Float32Array | undefined {
    const k = this.key(level, index);
    const t = this.cache.get(k);
    if (t) { this.cache.delete(k); this.cache.set(k, t); return t; }
    this.want(level, index);
    return undefined;
  }

  peek(level: number, index: number): Float32Array | undefined {
    return this.cache.get(this.key(level, index));
  }

  want(level: number, index: number) {
    if (level < 0 || level >= this.levels || index < 0) return;
    if (index * this.tileSize >= this.binsPerLevel[level]) return;
    const k = this.key(level, index);
    if (this.cache.has(k) || this.inflight.has(k) || this.failed.has(k)) return;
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
      const [level, index] = k.split(":");
      fetch(`/api/recordings/${this.recId}/tiles/${level}/${index}`)
        .then((r) => (r.ok ? r.arrayBuffer() : Promise.reject(new Error(String(r.status)))))
        .then((buf) => {
          this.cache.set(k, new Float32Array(buf));
          if (this.cache.size > MAX_TILES) this.cache.delete(this.cache.keys().next().value!);
          this.onLoad();
        })
        .catch(() => this.failed.add(k))
        .finally(() => { this.inflight.delete(k); this.pump(); });
    }
  }

  get pending() { return this.inflight.size + this.queue.length; }
}
