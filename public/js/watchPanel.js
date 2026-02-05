// public/js/watchPanel.js
import { createPanel, el } from "./panelKit.js";

let panel = null;
let videoEl = null;
let listEl = null;

function bus() {
  window.CSSOS = window.CSSOS || {};
  return window.CSSOS.bus;
}

function ensureVideo() {
  if (videoEl) return videoEl;
  videoEl = document.createElement("video");
  videoEl.controls = true;
  videoEl.playsInline = true;
  videoEl.preload = "metadata";
  videoEl.style.width = "100%";
  videoEl.style.maxHeight = "420px";
  return videoEl;
}

async function fetchLocalVideoList() {
  const resp = await fetch("/api/v1/media/local/video", { cache: "no-store" });
  const j = await resp.json().catch(() => null);
  if (!j || !j.ok) throw new Error(j?.error || "local video api failed");
  const items = Array.isArray(j.items) ? j.items : (Array.isArray(j.files) ? j.files : []);
  return items.map((it) => {
    if (typeof it === "string") return { url: it, title: it };
    return {
      url: it.url || it.path || it.href || "",
      title: it.title || it.name || it.filename || "video"
    };
  }).filter(x => x.url);
}

function pickRandom(arr) {
  return arr[Math.floor(Math.random() * arr.length)];
}

function resizeByAspect(vw, vh) {
  if (!panel || !vw || !vh) return;
  const aspect = vw / vh; // >1 landscape, <1 portrait
  // 目标：播放器区域更贴合，不让窗口过大
  const baseW = aspect >= 1 ? 720 : 420;
  const baseH = aspect >= 1 ? 520 : 720;
  panel.__pk?.setSize?.(baseW, baseH);
}

function playUrl(url) {
  const v = ensureVideo();
  v.src = url;
  v.onloadedmetadata = () => resizeByAspect(v.videoWidth, v.videoHeight);
  v.play().catch(() => {});
}

export async function playRandomLocalVideo() {
  ensureWatchPanel();
  const items = await fetchLocalVideoList();
  if (!items.length) return;

  const pick = pickRandom(items);
  playUrl(pick.url);
  panel.__pk?.bringToFront?.();
  return pick;
}

export function ensureWatchPanel() {
  if (panel && document.body.contains(panel)) return panel;

  listEl = el("div", { class: "media-list" });

  const body = el("div", { class: "media-wrap" }, [
    el("div", { class: "media-player" }, [ensureVideo()]),
    el("div", { class: "media-actions" }, [
      el("button", { class: "media-btn", type: "button", onclick: () => playRandomLocalVideo().catch(()=>{}) }, "Random Play")
    ]),
    listEl
  ]);

  panel = createPanel({
    id: "watch",
    title: "Watch",
    icon: "🎬",
    x: 980,
    y: 520,
    w: 560,
    h: 520,
    body
  });

  document.body.appendChild(panel);
  return panel;
}

export function addWatchCard({ title = "Video", subtitle = "", url = "" } = {}) {
  ensureWatchPanel();

  const input = el("input", { class: "media-input", value: url, placeholder: "Paste video URL…" });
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

export function mountWatchPanel() {
  const b = bus();
  b?.on?.("cssos:openPanel", ({ name } = {}) => {
    if (name !== "watch") return;
    ensureWatchPanel().__pk?.bringToFront?.();
  });
  console.log("[watchPanel] mounted");
}
