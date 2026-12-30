import "./style.css";
import { Labeler } from "./labeler";
import { api } from "./api";
import { esc } from "./labeler";
import { listOrder, renderList } from "./list";

const root = document.getElementById("app")!;
let current: Labeler | null = null;
let order: string[] = [];
let visit = 0;

async function route() {
  current?.dispose();
  current = null;
  const at = ++visit;
  const [path, query] = location.hash.split("?");
  const m = path.match(/^#\/(r|o)\/(.+)$/);
  if (m) {
    let id = m[2];
    if (m[1] === "o") { // by name, for links made elsewhere: #/o/<dataset>/<subject>/<name>?at=<unix seconds>&for=<seconds>
      const [dataset, subject, name] = id.split("/").map(decodeURIComponent);
      const found = (await api.recordings()).find((r) => r.dataset === dataset && r.subject === subject && r.name === name);
      if (at !== visit) return;
      if (!found) {
        root.innerHTML = `<div class="list"><p class="empty">There is no recording called ${esc(name ?? "")} here yet. <a href="#/">All recordings</a></p></div>`;
        return;
      }
      id = found.id;
    }
    order = await listOrder(id);
    if (at !== visit) return;
    current = new Labeler(root, {
      neighbor: (dir) => order[order.indexOf(id) + dir] ?? null,
      back: () => (location.hash = "#/"),
    });
    await current.open(id, new URLSearchParams(query));
  } else {
    order = await renderList(root);
  }
}

window.addEventListener("hashchange", route);
route();
