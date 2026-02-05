// public/js/LyricsGenerationEngine.js
// ============================================================
// CSSOS - LyricsGenerationEngine (strict done->autoplay)
// ============================================================

import {
  ensureForYouPanel,
  renderForYouMeta,
  ensureSceneRow,
  appendSceneDelta,
  markSceneDone,
} from "./foryouPanel.js";

import { getSettings, isAutoPlay, getAutoPlayMode } from "./settingsStore.js";
import { ensureListenPanel, playRandomLocalAudio } from "./listenPanel.js";
import { ensureWatchPanel, playRandomLocalVideo } from "./watchPanel.js";

function getBus() {
  window.CSSOS = window.CSSOS || {};
  return window.CSSOS.bus;
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

// NOTE: do NOT use `yield` in plain async function — must be async generator
async function* startSSE(items) {
  const resp = await fetch("/api/v1/lyrics/stream", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ items }),
  });

  if (!resp.ok) {
    const t = await resp.text().catch(() => "");
    throw new Error(`HTTP ${resp.status}: ${t.slice(0, 180)}`);
  }

  const reader = resp.body.getReader();
  const decoder = new TextDecoder("utf-8");
  let buf = "";

  while (true) {
    const { value, done } = await reader.read();
    if (done) break;

    buf += decoder.decode(value, { stream: true });

    // SSE frame delimiter
    const frames = buf.split("\n\n");
    buf = frames.pop() || "";

    for (const frame of frames) {
      const lines = frame
        .split("\n")
        .map((s) => s.replace(/\r$/, ""))
        .map((s) => s.trimEnd());

      let ev = "message";
      const dataLines = [];

      for (const ln of lines) {
        if (!ln) continue;
        if (ln.startsWith("event:")) ev = ln.slice(6).trim();
        else if (ln.startsWith("data:")) dataLines.push(ln.slice(5).trim());
      }

      const dataStr = dataLines.join("\n");
      let data = null;
      try {
        data = dataStr ? JSON.parse(dataStr) : null;
      } catch {
        data = null;
      }

      yield { event: ev, data };
    }
  }
}

export function mountLyricsGenerationEngine() {
  const bus = getBus();
  if (!bus?.on) {
    console.warn("[LyricsEngine] CSSOS.bus.on missing");
    return;
  }

  // Media commands from ForYou buttons
  bus.on("cssos:media", async (payload) => {
    const type = payload?.type;
    const action = payload?.action;

    if (type === "audio" && action === "random") {
      ensureListenPanel?.();
      await playRandomLocalAudio().catch(() => {});
    }

    if (type === "video" && action === "random") {
      ensureWatchPanel?.();
      await playRandomLocalVideo?.().catch?.(() => {});
    }
  });

  // Main trigger: spell -> generate -> done -> (optional autoplay)
  bus.on("cssos:spell", async (spell) => {
    const settings = getSettings(); // ensure defaults exist

    try {
      ensureForYouPanel();
      renderForYouMeta(spell);

      const group_id = String(spell?.group_id || "unknown_group");
      const scenes = Number(spell?.scenes || 1) || 1;

      // Build items
      const items = [];
      for (let s = 1; s <= scenes; s++) {
        const sceneTitle = scenes > 1 ? `Scene ${s}` : (spell?.title ? String(spell.title) : "Song");
        ensureSceneRow({ group_id, scene_no: s, title: sceneTitle });

        const promptBase = String(spell?.prompt || spell?.prompt_base || "");
        const scenePrompt = scenes > 1 ? `${promptBase}\n\n[Scene ${s}]` : promptBase;

        items.push({ group_id, scene_no: s, prompt: scenePrompt });
      }

      // Stream loop
      for await (const msg of startSSE(items)) {
        const { event, data } = msg;

        if (event === "sceneDelta") {
          const sn = Number(data?.scene_no || 0);
          const delta = String(data?.delta || "");
          if (sn && delta) appendSceneDelta(sn, delta);
        }

        if (event === "sceneDone") {
          const sn = Number(data?.scene_no || 0);
          if (sn) markSceneDone(sn, { collapse: true });
          await sleep(220);
        }

        if (event === "fatal") {
          console.error("[LyricsEngine] fatal:", data);
        }
      }

      // ✅ Strict autoplay only AFTER whole stream finished
      if (isAutoPlay()) {
        const mode = getAutoPlayMode();
        await sleep(260);

        if (mode === "watch") {
          ensureWatchPanel?.();
          await playRandomLocalVideo?.().catch?.(() => {});
        } else {
          ensureListenPanel?.();
          await playRandomLocalAudio().catch(() => {});
        }
      }
    } catch (e) {
      console.error("[LyricsEngine] run failed:", e);
    }
  });

  console.log("[lyricsEngine] mounted");
}
