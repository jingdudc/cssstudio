// public/js/micPanel.js
import { createPanel, el } from "./panelKit.js";
import { getSpellWord } from "./settingsStore.js";

function bus() {
  window.CSSOS = window.CSSOS || {};
  return window.CSSOS.bus;
}

let panel = null;
let raf = 0;
let audioCtx = null;
let analyser = null;
let micStream = null;
let recognition = null;

function stopMeters() {
  if (raf) cancelAnimationFrame(raf);
  raf = 0;
  try { micStream?.getTracks()?.forEach(t => t.stop()); } catch {}
  micStream = null;
  try { audioCtx?.close(); } catch {}
  audioCtx = null;
  analyser = null;
}

function startMeters(onLevel) {
  const loop = () => {
    if (!analyser) return;
    const arr = new Uint8Array(analyser.fftSize);
    analyser.getByteTimeDomainData(arr);
    // RMS
    let sum = 0;
    for (let i = 0; i < arr.length; i++) {
      const v = (arr[i] - 128) / 128;
      sum += v * v;
    }
    const rms = Math.sqrt(sum / arr.length);
    onLevel(rms);
    raf = requestAnimationFrame(loop);
  };
  loop();
}

async function ensureMicPermission(statusEl, levelEl) {
  if (micStream) return true;
  statusEl.textContent = "Requesting mic permission…";

  micStream = await navigator.mediaDevices.getUserMedia({ audio: true });
  statusEl.textContent = "Mic ready. Say the spell…";

  audioCtx = new (window.AudioContext || window.webkitAudioContext)();
  const src = audioCtx.createMediaStreamSource(micStream);
  analyser = audioCtx.createAnalyser();
  analyser.fftSize = 1024;
  src.connect(analyser);

  startMeters((lvl) => {
    // 0..~0.2
    const v = Math.min(1, lvl * 6);
    levelEl.style.setProperty("--lvl", String(v));
  });

  return true;
}

function startSpeechRecognition(statusEl, lastEl) {
  const Spell = getSpellWord();

  const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
  if (!SR) {
    statusEl.textContent = "Speech recognition not available on this device. Use text input below.";
    return;
  }

  if (recognition) {
    try { recognition.stop(); } catch {}
    recognition = null;
  }

  recognition = new SR();
  recognition.continuous = true;
  recognition.interimResults = true;
  recognition.lang = "zh-CN"; // 你也可以后续参数化

  recognition.onresult = (ev) => {
    let best = "";
    for (let i = ev.resultIndex; i < ev.results.length; i++) {
      const r = ev.results[i];
      const t = r?.[0]?.transcript || "";
      if (t.length > best.length) best = t;
    }
    best = String(best || "").trim();
    if (!best) return;

    lastEl.textContent = best;

    // ✅ 只有包含咒语才触发
    if (best.toUpperCase().includes(String(Spell).toUpperCase())) {
      statusEl.textContent = `Spell detected: ${Spell} ✓`;
      bus()?.emit?.("cssos:speech", best);
      // 触发一次后暂停识别（避免重复）
      try { recognition.stop(); } catch {}
      recognition = null;
    }
  };

  recognition.onerror = () => {
    statusEl.textContent = "Speech error. You can retry or use text input.";
  };

  recognition.onend = () => {
    // 不强制重启：用户可再次点“Listen”
    if (!recognition) return;
  };

  try {
    recognition.start();
    statusEl.textContent = "Listening… (say CSS …)";
  } catch {
    statusEl.textContent = "Cannot start speech. Use text input.";
  }
}

export function ensureMicPanel() {
  if (panel && document.body.contains(panel)) return panel;

  const statusEl = el("div", { class: "mic-status" }, "Tap Mic to enable.");
  const lastEl = el("div", { class: "mic-last" }, "");

  const levelEl = el("div", { class: "mic-level" }, [
    el("div", { class: "mic-ripple" }),
    el("div", { class: "mic-core" }, "🎙️"),
  ]);

  const btnMic = el("button", { class: "mic-btn", type: "button" }, "Mic");
  const btnListen = el("button", { class: "mic-btn", type: "button" }, "Listen");
  const btnStop = el("button", { class: "mic-btn", type: "button" }, "Stop");

  const input = el("input", {
    class: "mic-input",
    placeholder: "Type: CSS / 请写一首《嫦娥奔月》，CSS",
    value: ""
  });

  const btnSend = el("button", { class: "mic-btn mic-btn--primary", type: "button" }, "Send");

  btnMic.addEventListener("click", async () => {
    try {
      await ensureMicPermission(statusEl, levelEl);
    } catch (e) {
      statusEl.textContent = `Mic denied: ${String(e?.message || e)}`;
    }
  });

  btnListen.addEventListener("click", async () => {
    try {
      await ensureMicPermission(statusEl, levelEl);
      startSpeechRecognition(statusEl, lastEl);
    } catch (e) {
      statusEl.textContent = `Mic error: ${String(e?.message || e)}`;
    }
  });

  btnStop.addEventListener("click", () => {
    statusEl.textContent = "Stopped.";
    lastEl.textContent = "";
    try { recognition?.stop(); } catch {}
    recognition = null;
    stopMeters();
  });

  btnSend.addEventListener("click", () => {
    const t = String(input.value || "").trim();
    if (!t) return;
    statusEl.textContent = "Text sent.";
    lastEl.textContent = t;
    bus()?.emit?.("cssos:speech", t);
  });

  const body = el("div", { class: "mic-wrap" }, [
    levelEl,
    statusEl,
    lastEl,
    el("div", { class: "mic-row" }, [btnMic, btnListen, btnStop]),
    el("div", { class: "mic-row" }, [input, btnSend]),
  ]);

  panel = createPanel({
    id: "mic",
    title: "Mic",
    icon: "🎙️",
    x: 24,
    y: 520,
    w: 360,
    h: 320,
    minW: 320,
    minH: 260,
    body
  });

  document.body.appendChild(panel);
  return panel;
}

export function mountMicPanel() {
  const b = bus();
  ensureMicPanel();

  b?.on?.("cssos:openPanel", ({ name } = {}) => {
    if (name !== "mic") return;
    const p = ensureMicPanel();
    p?.__pk?.bringToFront?.();
  });

  console.log("[micPanel] mounted");
}
