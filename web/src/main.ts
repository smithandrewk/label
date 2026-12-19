import "./style.css";
import { Labeler } from "./labeler";
import { listOrder, renderList } from "./list";

const root = document.getElementById("app")!;
let current: Labeler | null = null;
let order: string[] = [];

async function route() {
  current?.dispose();
  current = null;
  const m = location.hash.match(/^#\/r\/(.+)$/);
  if (m) {
    order = await listOrder();
    const id = m[1];
    current = new Labeler(root, {
      neighbor: (dir) => order[order.indexOf(id) + dir] ?? null,
      back: () => (location.hash = "#/"),
    });
    await current.open(id);
  } else {
    order = await renderList(root);
  }
}

window.addEventListener("hashchange", route);
route();
