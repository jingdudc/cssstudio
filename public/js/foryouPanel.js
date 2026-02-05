// public/js/foryouPanel.js
// ============================================================
// CSSOS - ForYouPanel (scene rows + typewriter + collapse + media buttons)
// ============================================================

import { createPanel, el } from "./panelKit.js";

function getBus() {
  window.CSSOS = window.CSSOS || {};
  return window.CSSOS.bus;
}

let _panel = null;
let _root = null;

const _sceneState = new Map(); // scene_no -> { row, contentEl, typer }

function ensureRoot() {
  if (_root) return _root;

  _root = el("div", { class: "fy-root" });

  const meta = el("div", { class: "fy-meta", id: "fy-meta" }, "");
  const list = el("div", { class: "fy-list", id: "fy-list" });

  _root.appendChild(meta);
  _root.appendChild(list);
  return _root;
}

export function ensureForYouPanel() {
  if (_panel && document.body.contains(_panel)) return _panel;

  const bus = getBus();

  const body = ensureRoot();
  _panel = createPanel({
    id: "foryou",
    title: "For You",
    icon: "🍃",
    x: 24,
    y: 24,
    w: 520,
    h: 420,
    body,
    onSettings: () => bus?.emit?.("cssos:openPanel", { name: "settings" }),
  });

  document.body.appendChild(_panel);
  return _panel;
}

export function renderForYouMeta(spell) {
  const meta = document.getElementById("fy-meta");
  if (!meta) return;
  const title = spell?.title ? String(spell.title) : "CSS Imagination";
  const scenes = Number(spell?.scenes || 1) || 1;
  meta.textContent = `${title} · scenes=${scenes}`;
}

function createSceneRow({ scene_no, title }) {
  const bus = getBus();

  const titleLeft = el("div", { class: "fy-row-title" }, title || `Scene ${scene_no}`);
  const status = el("div", { class: "fy-row-status", id: `fy-status-${scene_no}` }, "generating…");

  const btnListen = el("button", { class: "fy-pill", type: "button", title: "Listen (random)" }, "听");
  const btnWatch = el("button", { class: "fy-pill", type: "button", title: "Watch (random)" }, "看");

  btnListen.addEventListener("click", (e) => {
    e.stopPropagation();
    bus?.emit?.("cssos:media", { type: "audio", action: "random", scene_no });
    bus?.emit?.("cssos:openPanel", { name: "listen" });
  });

  btnWatch.addEventListener("click", (e) => {
    e.stopPropagation();
    bus?.emit?.("cssos:media", { type: "video", action: "random", scene_no });
    bus?.emit?.("cssos:openPanel", { name: "watch" });
  });

  const right = el("div", { class: "fy-row-actions" }, btnListen, btnWatch);
  const head = el("div", { class: "fy-row-head" }, el("div", { class: "fy-row-head-left" }, titleLeft, status), right);

  const content = el("div", { class: "fy-row-content", id: `fy-content-${scene_no}` }, "");
  const row = el("div", { class: "fy-row", "data-scene": String(scene_no) }, head, content);

  return { row, content, status };
}

export function ensureSceneRow({ group_id, scene_no, title }) {
  ensureForYouPanel();
  const list = document.getElementById("fy-list");
  if (!list) return;

  if (_sceneState.has(scene_no)) return;

  const { row, content, status } = createSceneRow({ scene_no, title });
  list.insertBefore(row, list.firstChild);

  _sceneState.set(scene_no, {
    group_id,
    row,
    contentEl: content,
    statusEl: status,
    buffer: "",
    revealing: "",
    timer: null,
    done: false,
  });
}

function startTyper(st) {
  if (st.timer) return;
  st.timer = window.setInterval(() => {
    if (!st.buffer) return;
    // 每 tick 吐出少量字符，制造“滴滴答答流水打字机”
    const chunk = st.buffer.slice(0, 6);
    st.buffer = st.buffer.slice(6);
    st.revealing += chunk;
    st.contentEl.textContent = st.revealing;
  }, 30);
}

export function appendSceneDelta(scene_no, delta) {
  const st = _sceneState.get(scene_no);
  if (!st || st.done) return;
  st.buffer += String(delta || "");
  startTyper(st);
}

export function markSceneDone(scene_no, { collapse = true } = {}) {
  const st = _sceneState.get(scene_no);
  if (!st) return;
  st.done = true;

  // flush remaining
  if (st.timer) {
    clearInterval(st.timer);
    st.timer = null;
  }
  st.revealing += st.buffer;
  st.buffer = "";
  st.contentEl.textContent = st.revealing;

  st.statusEl.textContent = "done";

  if (collapse) {
    // ✅ Done 收起：只收内容，不收头部（听/看按钮永久保留）
    st.contentEl.style.display = "none";
    st.row.classList.add("fy-collapsed");
  }
}

// Dock 打开
export function mountForYouPanel() {
  const bus = getBus();
  bus?.on?.("cssos:openPanel", ({ name } = {}) => {
    if (name !== "foryou") return;
    const p = ensureForYouPanel();
    p?.__pk?.bringToFront?.();
  });
  console.log("[foryou] mounted");
}
