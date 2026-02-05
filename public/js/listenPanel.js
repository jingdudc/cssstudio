// public/js/listenPanel.js
import { createPanel, el } from "./panelKit.js";

let panel = null;
let audioEl = null;
let listEl = null;

function bus() {
  window.CSSOS = window.CSSOS || {};
  return window.CSSOS.bus;
}

function ensureAudio() {
  if (audioEl) return audioEl;
  audioEl = document.createElement("audio");
  audioEl.controls = true;
  audioEl.preload = "none";
  audioEl.style.width = "100%";
  return audioEl;
}

async function fetchLocalAudioList() {
  const resp = await fetch("/api/v1/media/local/audio", { cache: "no-store" });
  const j = await resp.json().catch(() => null);
  if (!j || !j.ok) throw new Error(j?.error || "local audio api failed");
  const items = Array.isArray(j.items) ? j.items : (Array.isArray(j.files) ? j.files : []);
  return items.map((it) => {
    if (typeof it === "string") return { url: it, title: it };
    return {
      url: it.url || it.path || it.href || "",
      title: it.title || it.name || it.filename || "audio"
    };
  }).filter(x => x.url);
}

function pickRandom(arr) {
  return arr[Math.floor(Math.random() * arr.length)];
}

function playUrl(url) {
  const a = ensureAudio();
  a.src = url;
  a.play().catch(() => {});
}

export async function playRandomLocalAudio() {
  ensureListenPanel();
  const items = await fetchLocalAudioList();
  if (!items.length) return;

  const pick = pickRandom(items);
  playUrl(pick.url);
  if (panel) panel.__pk?.bringToFront?.();
  return pick;
}

export function ensureListenPanel() {
  if (panel && document.body.contains(panel)) return panel;

  listEl = el("div", { class: "media-list" });

  const body = el("div", { class: "media-wrap" }, [
    el("div", { class: "media-player" }, [ensureAudio()]),
    el("div", { class: "media-actions" }, [
      el("button", { class: "media-btn", type: "button", onclick: () => playRandomLocalAudio().catch(()=>{}) }, "Random Play")
    ]),
    listEl
  ]);

  panel = createPanel({
    id: "listen",
    title: "Listen",
    icon: "🎧",
    x: 420,
    y: 520,
    w: 520,
    h: 420,
    body
  });

  document.body.appendChild(panel);
  return panel;
}

// ✅ 你之前担心“没有 export addListenCard”——这里明确提供（兼容旧逻辑）
export function addListenCard({ title = "Audio", subtitle = "", url = "" } = {}) {
  ensureListenPanel();

  const input = el("input", { class: "media-input", value: url, placeholder: "Paste audio URL…" });
  const status = el("div", { class: "media-muted" }, subtitle);

  const btnPlay = el("button", { class: "media-btn", type: "button" }, "Play");
  btnPlay.addEventListener("click", () => {
    const u = String(input.value || "").trim();
    if (!u) return;
    playUrl(u);
    status.textContent = "Playing…";
  });

  const row = el("div", { class: "media-card" }, [
    el("div", { class: "media-card-title" }, title),
    input,
    el("div", { class: "media-actions" }, [btnPlay]),
    status,
  ]);

  listEl?.appendChild(row);
  panel.__pk?.bringToFront?.();
  return row;
}

export function mountListenPanel() {
  const b = bus();
  b?.on?.("cssos:openPanel", ({ name } = {}) => {
    if (name !== "listen") return;
    ensureListenPanel().__pk?.bringToFront?.();
  });
  console.log("[listenPanel] mounted");
}
