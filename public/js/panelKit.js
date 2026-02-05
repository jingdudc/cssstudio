// public/js/panelKit.js
// ============================================================
// CSSOS PanelKit (createPanel + drag + resize + 4 buttons)
// - Bigger drag handle, touch threshold
// - Never allow panel outside viewport (10px margin)
// - Bring-to-front on pointerdown
// - Backward-compat exports: createPanel, el, mountPanelBehavior
// ============================================================

const MARGIN = 10;
const DRAG_THRESHOLD_PX = 6;

function clamp(v, min, max) {
  return Math.max(min, Math.min(max, v));
}

function viewport() {
  const w = Math.max(document.documentElement.clientWidth || 0, window.innerWidth || 0);
  const h = Math.max(document.documentElement.clientHeight || 0, window.innerHeight || 0);
  return { w, h };
}

let _z = 20000;

export function el(tag, attrs = {}, ...children) {
  const node = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (k === "class") node.className = v;
    else if (k === "style" && v && typeof v === "object") Object.assign(node.style, v);
    else if (k.startsWith("on") && typeof v === "function") node.addEventListener(k.slice(2), v);
    else if (v === true) node.setAttribute(k, "");
    else if (v !== false && v != null) node.setAttribute(k, String(v));
  }
  for (const ch of children.flat()) {
    if (ch == null) continue;
    node.appendChild(typeof ch === "string" ? document.createTextNode(ch) : ch);
  }
  return node;
}

function bringToFront(panel) {
  _z += 1;
  panel.style.zIndex = String(_z);
}

function keepInViewport(panel) {
  const { w, h } = viewport();
  const rect = panel.getBoundingClientRect();

  // top-left and bottom-right must stay inside with margin
  const minLeft = MARGIN;
  const minTop = MARGIN;
  const maxLeft = w - MARGIN - rect.width;
  const maxTop = h - MARGIN - rect.height;

  const newLeft = clamp(rect.left, minLeft, Math.max(minLeft, maxLeft));
  const newTop = clamp(rect.top, minTop, Math.max(minTop, maxTop));

  panel.style.left = `${Math.round(newLeft)}px`;
  panel.style.top = `${Math.round(newTop)}px`;
}

function setPos(panel, x, y) {
  panel.style.left = `${Math.round(x)}px`;
  panel.style.top = `${Math.round(y)}px`;
  keepInViewport(panel);
}

function setSize(panel, w, h) {
  const minW = Number(panel.getAttribute("data-minw") || 280);
  const minH = Number(panel.getAttribute("data-minh") || 160);
  panel.style.width = `${Math.round(Math.max(minW, w))}px`;
  panel.style.height = `${Math.round(Math.max(minH, h))}px`;
  keepInViewport(panel);
}

function toggleCollapsed(panel, force) {
  const body = panel.querySelector(".pk-body");
  if (!body) return;
  const isCollapsed = panel.getAttribute("data-collapsed") === "1";
  const next = typeof force === "boolean" ? force : !isCollapsed;
  panel.setAttribute("data-collapsed", next ? "1" : "0");
  body.style.display = next ? "none" : "";
}

function toggleLocked(panel, force) {
  const isLocked = panel.getAttribute("data-locked") === "1";
  const next = typeof force === "boolean" ? force : !isLocked;
  panel.setAttribute("data-locked", next ? "1" : "0");
  const resize = panel.querySelector(".pk-resize");
  if (resize) resize.style.display = next ? "none" : "";
}

function mountDrag(panel, header) {
  let pointerId = null;
  let startX = 0, startY = 0;
  let baseLeft = 0, baseTop = 0;
  let moved = false;

  header.style.touchAction = "none"; // important for mobile drag
  header.addEventListener("pointerdown", (e) => {
    // allow clicking buttons without starting drag
    if (e.target?.closest?.(".pk-btn")) return;
    if (panel.getAttribute("data-locked") === "1") return;

    bringToFront(panel);

    pointerId = e.pointerId;
    header.setPointerCapture(pointerId);

    const rect = panel.getBoundingClientRect();
    startX = e.clientX;
    startY = e.clientY;
    baseLeft = rect.left;
    baseTop = rect.top;
    moved = false;
  });

  header.addEventListener("pointermove", (e) => {
    if (pointerId == null || e.pointerId !== pointerId) return;
    const dx = e.clientX - startX;
    const dy = e.clientY - startY;

    if (!moved) {
      if (Math.hypot(dx, dy) < DRAG_THRESHOLD_PX) return;
      moved = true;
    }

    setPos(panel, baseLeft + dx, baseTop + dy);
  });

  function end(e) {
    if (pointerId == null || e.pointerId !== pointerId) return;
    try { header.releasePointerCapture(pointerId); } catch {}
    pointerId = null;
  }

  header.addEventListener("pointerup", end);
  header.addEventListener("pointercancel", end);
}

function mountResize(panel, handle) {
  let pointerId = null;
  let startX = 0, startY = 0;
  let baseW = 0, baseH = 0;

  handle.style.touchAction = "none";
  handle.addEventListener("pointerdown", (e) => {
    if (panel.getAttribute("data-locked") === "1") return;
    bringToFront(panel);

    pointerId = e.pointerId;
    handle.setPointerCapture(pointerId);

    const rect = panel.getBoundingClientRect();
    startX = e.clientX;
    startY = e.clientY;
    baseW = rect.width;
    baseH = rect.height;
    e.preventDefault();
    e.stopPropagation();
  });

  handle.addEventListener("pointermove", (e) => {
    if (pointerId == null || e.pointerId !== pointerId) return;
    const dx = e.clientX - startX;
    const dy = e.clientY - startY;
    setSize(panel, baseW + dx, baseH + dy);
  });

  function end(e) {
    if (pointerId == null || e.pointerId !== pointerId) return;
    try { handle.releasePointerCapture(pointerId); } catch {}
    pointerId = null;
  }

  handle.addEventListener("pointerup", end);
  handle.addEventListener("pointercancel", end);
}

/**
 * createPanel({
 *  id, title, icon, x,y,w,h,
 *  body: HTMLElement,
 *  onClose, onSettings
 * })
 */
export function createPanel(opts = {}) {
  const id = String(opts.id || `panel_${Math.random().toString(16).slice(2)}`);
  const title = String(opts.title || "Panel");
  const icon = String(opts.icon || "");
  const x = Number(opts.x ?? 40);
  const y = Number(opts.y ?? 40);
  const w = Number(opts.w ?? 520);
  const h = Number(opts.h ?? 420);

  const headerIcon = el("div", { class: "pk-ico" }, icon || "●");
  const headerTitle = el("div", { class: "pk-title" }, title);

  const btnMin = el("button", { class: "pk-btn pk-min", type: "button", title: "Minimize" }, "–");
  const btnSet = el("button", { class: "pk-btn pk-set", type: "button", title: "Settings" }, "⚙");
  const btnLock = el("button", { class: "pk-btn pk-lock", type: "button", title: "Lock" }, "🔒");
  const btnClose = el("button", { class: "pk-btn pk-close", type: "button", title: "Close" }, "×");

  const headerLeft = el("div", { class: "pk-hl" }, headerIcon, headerTitle);
  const headerRight = el("div", { class: "pk-hr" }, btnMin, btnSet, btnLock, btnClose);

  const header = el("div", { class: "pk-header" }, headerLeft, headerRight);

  const body = el("div", { class: "pk-body" });
  if (opts.body instanceof HTMLElement) body.appendChild(opts.body);

  const resize = el("div", { class: "pk-resize", title: "Resize" });

  const panel = el("div", { class: "pk-panel", id: `panel-${id}` }, header, body, resize);

  panel.setAttribute("data-panel-id", id);
  panel.setAttribute("data-collapsed", "0");
  panel.setAttribute("data-locked", "0");
  panel.setAttribute("data-minw", String(opts.minW ?? 300));
  panel.setAttribute("data-minh", String(opts.minH ?? 180));

  // initial geometry
  panel.style.position = "fixed";
  panel.style.left = `${Math.round(x)}px`;
  panel.style.top = `${Math.round(y)}px`;
  panel.style.width = `${Math.round(w)}px`;
  panel.style.height = `${Math.round(h)}px`;

  // bring to front on any pointerdown
  panel.addEventListener("pointerdown", () => bringToFront(panel), { passive: true });

  // buttons
  btnMin.addEventListener("click", (e) => {
    e.stopPropagation();
    toggleCollapsed(panel);
  });

  btnSet.addEventListener("click", (e) => {
    e.stopPropagation();
    // settings also can toggle body (user preference)
    toggleCollapsed(panel, false);
    if (typeof opts.onSettings === "function") opts.onSettings(panel);
  });

  btnLock.addEventListener("click", (e) => {
    e.stopPropagation();
    toggleLocked(panel);
  });

  btnClose.addEventListener("click", (e) => {
    e.stopPropagation();
    try { opts.onClose?.(panel); } catch {}
    panel.remove();
  });

  // drag / resize
  mountDrag(panel, header);
  mountResize(panel, resize);

  // keep inside on resize/orientation
  const onWin = () => keepInViewport(panel);
  window.addEventListener("resize", onWin);
  window.addEventListener("orientationchange", onWin);

  // attach helper methods (so your other files can call)
  panel.__pk = {
    bringToFront: () => bringToFront(panel),
    setPos: (nx, ny) => setPos(panel, nx, ny),
    setSize: (nw, nh) => setSize(panel, nw, nh),
    collapse: (v) => toggleCollapsed(panel, v),
    lock: (v) => toggleLocked(panel, v),
    keepInViewport: () => keepInViewport(panel),
  };

  // ensure inside now
  requestAnimationFrame(() => keepInViewport(panel));
  bringToFront(panel);

  return panel;
}

// Backward compatibility: old code may import these names
export function mountPanelBehavior(panel) {
  // No-op: createPanel already mounts behavior
  return panel;
}
