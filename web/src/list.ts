import { api, RecordingSummary } from "./api";
import { esc, fmtDur } from "./labeler";

const KEY = "label.filter";

export async function renderList(root: HTMLElement): Promise<string[]> {
  const all = await api.recordings();
  let f: { dataset?: string; subject?: string } = {};
  try { f = JSON.parse(sessionStorage.getItem(KEY) || "{}"); } catch { /* no storage */ }
  const datasets = [...new Set(all.map((r) => r.dataset))];
  const draw = () => {
    const subjects = [...new Set(all.filter((r) => !f.dataset || r.dataset === f.dataset).map((r) => r.subject))];
    const rows = all.filter((r) => (!f.dataset || r.dataset === f.dataset) && (!f.subject || r.subject === f.subject));
    const hours = rows.reduce((a, r) => a + r.n_samples / r.sample_rate_hz / 3600, 0);
    root.innerHTML = `<div class="list">
      <header class="bar"><h1>Label</h1><div class="spacer"></div>
        <a class="btn" href="/api/export/events.csv${f.dataset ? `?dataset=${encodeURIComponent(f.dataset)}` : ""}">Export events CSV</a></header>
      <div class="filters">
        <label>Dataset <select id="f-dataset"><option value="">all</option>${datasets.map((d) => `<option ${d === f.dataset ? "selected" : ""}>${esc(d)}</option>`).join("")}</select></label>
        <label>Subject <select id="f-subject"><option value="">all</option>${subjects.map((s) => `<option ${s === f.subject ? "selected" : ""}>${esc(s)}</option>`).join("")}</select></label>
        <span class="muted">${rows.length} recordings · ${hours.toFixed(1)} h</span>
      </div>
      ${all.length === 0 ? `<p class="empty">No recordings yet. Ingest one with <code>label ingest &lt;dir&gt;</code> or a converter.</p>` : ""}
      <div class="tablewrap"><table><thead><tr><th>Dataset</th><th>Subject</th><th>Recording</th><th class="num">Length</th><th>Signal</th><th>Events by layer</th></tr></thead>
      <tbody>${rows.map((r) => row(r)).join("")}</tbody></table></div></div>`;
    root.querySelector<HTMLSelectElement>("#f-dataset")!.onchange = (e) => { f = { dataset: (e.target as HTMLSelectElement).value || undefined }; save(); draw(); };
    root.querySelector<HTMLSelectElement>("#f-subject")!.onchange = (e) => { f.subject = (e.target as HTMLSelectElement).value || undefined; save(); draw(); };
    root.querySelectorAll<HTMLElement>("tr[data-id]").forEach((tr) => (tr.onclick = () => (location.hash = `#/r/${tr.dataset.id}`)));
    order = rows.map((r) => r.id);
  };
  const save = () => { try { sessionStorage.setItem(KEY, JSON.stringify(f)); } catch { /* no storage */ } };
  let order: string[] = [];
  draw();
  return order;
}

function row(r: RecordingSummary) {
  const counts = Object.entries(r.event_counts ?? {}).map(([s, n]) => `<span class="pill">${esc(s)} ${n}</span>`).join(" ");
  return `<tr data-id="${r.id}" tabindex="0"><td>${esc(r.dataset)}</td><td><b>${esc(r.subject)}</b></td>
    <td>${esc(r.name)}${r.duplicate_of ? ` <span class="pill warn" title="Opening samples match ${r.duplicate_of}">duplicate</span>` : ""}</td>
    <td class="num">${fmtDur(r.n_samples / r.sample_rate_hz)}</td>
    <td class="muted">${r.sample_rate_hz} Hz · ${r.channels.length} ch${r.clock === "synthetic" ? " · no clock" : ""}</td><td>${counts}</td></tr>`;
}

export async function listOrder(): Promise<string[]> {
  const all = await api.recordings();
  let f: { dataset?: string; subject?: string } = {};
  try { f = JSON.parse(sessionStorage.getItem(KEY) || "{}"); } catch { /* no storage */ }
  return all.filter((r) => (!f.dataset || r.dataset === f.dataset) && (!f.subject || r.subject === f.subject)).map((r) => r.id);
}
