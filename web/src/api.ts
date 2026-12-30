export interface Label { name: string; color: string; ord: number; layer_only: number }

export interface Ev {
  id: string; recording_id: string; source: string; label: string;
  start_ns: number; end_ns: number; note: string | null; version: number; deleted: boolean;
}

export interface RecordingSummary {
  id: string; dataset: string; subject: string; name: string;
  sample_rate_hz: number; channels: string[]; n_samples: number; duration_ns: number;
  clock: "wall" | "synthetic"; start_ns: number; levels: number;
  duplicate_of: string | null; origin: string | null;
  feed: "open" | "closed" | null; // open: still growing at its end
  rev: number; tz: string | null; approx: string | null;
  event_counts?: Record<string, number>;
}

export interface Recording extends RecordingSummary {
  tile: number; labels: Label[]; events: Ev[]; user: string;
}

export class ApiError extends Error {
  constructor(public status: number, message: string, public body: any) { super(message); }
}

async function call<T>(method: string, url: string, body?: unknown): Promise<T> {
  const res = await fetch(url, {
    method,
    headers: body === undefined ? {} : { "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let data: any = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = { detail: text.slice(0, 200) }; }
  if (!res.ok) throw new ApiError(res.status, data?.detail ?? res.statusText, data);
  return data as T;
}

export const api = {
  recordings: () => call<RecordingSummary[]>("GET", "/api/recordings"),
  recording: (id: string) => call<Recording>("GET", `/api/recordings/${id}`),
  create: (rec: string, e: { label: string; start_ns: number; end_ns: number }) =>
    call<Ev>("POST", `/api/recordings/${rec}/events`, e),
  copy: (rec: string, ids: string[]) => call<Ev[]>("POST", `/api/recordings/${rec}/copy`, { event_ids: ids }),
  update: (id: string, version: number, fields: Partial<Pick<Ev, "label" | "start_ns" | "end_ns" | "note">>) =>
    call<Ev>("PATCH", `/api/events/${id}`, { version, ...fields }),
  remove: (id: string, version: number) => call<Ev>("POST", `/api/events/${id}/delete`, { version }),
  restore: (id: string, version: number) => call<Ev>("POST", `/api/events/${id}/restore`, { version }),
  addLabel: (dataset: string, name: string) => call<Label[]>("POST", "/api/labels", { dataset, name }),
};
