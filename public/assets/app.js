/* public/assets/app.js
 * CSS Studio — Two-image glass breathing (mic inertia)
 * - No mic / silence: still breathes softly (never stops)
 * - Mic granted: audio modulates speed + contrast smoothly with inertia
 * - All key knobs are parameterized (including logo/strap layout extremes)
 */
(() => {
  "use strict";

  // ---------------------------
  // 1) PARAMETERS (URL + defaults)
  // ---------------------------
  const DEFAULTS = {
    // Images
    imgA: "/assets/a.webp",
    imgB: "/assets/b.webp",

    // --- Breathing timing (ms) ---
    // Base (no mic / silence)
    baseSwapMs: 2400, // how often we "lean" to the other image
    baseFadeMs: 1800, // how long crossfade takes (should be <= swap)
    // Fastest (loud voice)
    minSwapMs: 700,
    minFadeMs: 520,

    // --- Audio sensing ---
    noiseFloor: 0.03,     // ignore below this RMS
    audioGain: 3.2,       // boost after noiseFloor
    curve: 1.6,           // non-linear response; higher => more sensitive near louder parts

    // --- Inertia (smoothness) ---
    attack: 0.18,         // how fast it reacts to voice
    release: 0.045,       // how slowly it returns to calm (smaller => smoother)

    // --- Visual feel (opacity shaping) ---
    minAlpha: 0.12,
    maxAlpha: 0.98,

    // --- Idle motion even with mic granted but silence ---
    idleBoost: 0.12,

    // --- Orb-size estimation model ---
    orbFracDesktop: 0.54,
    orbFracMobile: 0.62,
    orbTargetDesktop: 0.20, // ≈ 1/5
    orbTargetMobile: 0.33,  // ≈ 1/3
    imgMinVmin: 14,
    imgMaxVmin: 70,

    // --- Layout extremes for "logo + slogan" ---
    logoY: 50,
    logoYMin: 0,
    logoYMax: 100,

    sloganY: 96,
    sloganYMin: 0,
    sloganYMax: 100,

    edgePadPx: 0,
  };

  const qs = new URLSearchParams(location.search);

  const num = (k, d) => {
    const v = qs.get(k);
    if (v === null || v === "") return d;
    const n = Number(v);
    return Number.isFinite(n) ? n : d;
  };

  const str = (k, d) => {
    const v = qs.get(k);
    return v === null || v === "" ? d : v;
  };

  const CFG = {
    imgA: str("a", DEFAULTS.imgA),
    imgB: str("b", DEFAULTS.imgB),

    baseSwapMs: num("baseSwap", DEFAULTS.baseSwapMs),
    baseFadeMs: num("baseFade", DEFAULTS.baseFadeMs),
    minSwapMs: num("minSwap", DEFAULTS.minSwapMs),
    minFadeMs: num("minFade", DEFAULTS.minFadeMs),

    noiseFloor: num("floor", DEFAULTS.noiseFloor),
    audioGain: num("gain", DEFAULTS.audioGain),
    curve: num("curve", DEFAULTS.curve),

    attack: num("attack", DEFAULTS.attack),
    release: num("release", DEFAULTS.release),

    minAlpha: num("minAlpha", DEFAULTS.minAlpha),
    maxAlpha: num("maxAlpha", DEFAULTS.maxAlpha),
    idleBoost: num("idle", DEFAULTS.idleBoost),

    orbFracDesktop: num("orbFracD", DEFAULTS.orbFracDesktop),
    orbFracMobile: num("orbFracM", DEFAULTS.orbFracMobile),
    orbTargetDesktop: num("orbD", DEFAULTS.orbTargetDesktop),
    orbTargetMobile: num("orbM", DEFAULTS.orbTargetMobile),
    imgMinVmin: num("minV", DEFAULTS.imgMinVmin),
    imgMaxVmin: num("maxV", DEFAULTS.imgMaxVmin),

    logoY: num("logoY", DEFAULTS.logoY),
    logoYMin: num("logoYMin", DEFAULTS.logoYMin),
    logoYMax: num("logoYMax", DEFAULTS.logoYMax),

    sloganY: num("sloganY", DEFAULTS.sloganY),
    sloganYMin: num("sloganYMin", DEFAULTS.sloganYMin),
    sloganYMax: num("sloganYMax", DEFAULTS.sloganYMax),

    edgePadPx: num("pad", DEFAULTS.edgePadPx),
  };

  const clamp = (x, a, b) => Math.max(a, Math.min(b, x));
  const smoothstep = (t) => t * t * (3 - 2 * t);

  // ---------------------------
  // 2) DOM BUILD
  // ---------------------------
  const root = document.documentElement;

  document.body.style.margin = "0";
  document.body.style.background = "#000";
  document.body.style.overflow = "hidden";

  const stage = document.getElementById("stage") || document.body;

  const orbStage = document.createElement("div");
  orbStage.id = "orbStage";
  orbStage.style.position = "fixed";
  orbStage.style.inset = "0";
  orbStage.style.display = "grid";
  orbStage.style.placeItems = "center";
  orbStage.style.background = "#000";
  orbStage.style.userSelect = "none";

  const stack = document.createElement("div");
  stack.id = "orbStack";
  stack.style.position = "relative";
  stack.style.width = "min(60vmin, 720px)";
  stack.style.height = "auto";
  stack.style.aspectRatio = "16 / 9";
  stack.style.transform = "translateZ(0)";

  const img1 = new Image();
  const img2 = new Image();
  img1.decoding = "async";
  img2.decoding = "async";
  img1.loading = "eager";
  img2.loading = "eager";
  img1.alt = "CSS Studio orb A";
  img2.alt = "CSS Studio orb B";
  img1.src = CFG.imgA;
  img2.src = CFG.imgB;

  const commonImgStyle = (im) => {
    im.style.position = "absolute";
    im.style.inset = "0";
    im.style.width = "100%";
    im.style.height = "100%";
    im.style.objectFit = "contain";
    im.style.objectPosition = "center";
    im.style.opacity = "0";
    im.style.transition = "opacity 800ms linear";
    im.style.willChange = "opacity, filter, transform";
    im.style.transform = "translateZ(0)";
    im.draggable = false;
  };
  commonImgStyle(img1);
  commonImgStyle(img2);

  stack.appendChild(img1);
  stack.appendChild(img2);
  orbStage.appendChild(stack);

  // Put behind UI
  orbStage.style.zIndex = "1";
  stage.prepend(orbStage);

  // Link to existing HUD elements
  const badgeEl = document.getElementById("micBadge");
  const micBtn = document.getElementById("micButton");

  const setBadge = (t) => {
    if (badgeEl) badgeEl.textContent = t;
  };

  // Expose layout vars (for your future Settings panel)
  const setLayoutVars = () => {
    const ly = clamp(CFG.logoY, CFG.logoYMin, CFG.logoYMax);
    const sy = clamp(CFG.sloganY, CFG.sloganYMin, CFG.sloganYMax);
    root.style.setProperty("--css-logo-y", `${ly}vh`);
    root.style.setProperty("--css-slogan-y", `${sy}vh`);
    root.style.setProperty("--css-edge-pad", `${Math.max(0, CFG.edgePadPx)}px`);
  };
  setLayoutVars();

  // ---------------------------
  // 3) SIZE MODEL (orb-based)
  // ---------------------------
  function computeStackWidthVmin() {
    const isMobile = matchMedia("(max-width: 768px)").matches;
    const vmin = Math.min(window.innerWidth, window.innerHeight);
    const orbTarget = isMobile ? CFG.orbTargetMobile : CFG.orbTargetDesktop;
    const orbFrac = isMobile ? CFG.orbFracMobile : CFG.orbFracDesktop;

    const targetOrbPx = orbTarget * vmin;
    const imgPx = targetOrbPx / Math.max(0.25, orbFrac);

    const imgVmin = (imgPx / vmin) * 100;
    return clamp(imgVmin, CFG.imgMinVmin, CFG.imgMaxVmin);
  }

  function applyStackSize() {
    const w = computeStackWidthVmin();
    stack.style.width = `${w}vmin`;
    stack.style.aspectRatio = "16 / 9";
  }

  window.addEventListener("resize", applyStackSize, { passive: true });
  applyStackSize();

  // ---------------------------
  // 4) BREATHING ENGINE
  // ---------------------------
  let phase = 0;
  let speed = 1;
  let targetSpeed = 1;
  let audioReady = false;

  function setFadeMs(ms) {
    const m = Math.max(120, ms | 0);
    img1.style.transition = `opacity ${m}ms linear`;
    img2.style.transition = `opacity ${m}ms linear`;
  }

  function speedToSwapMs(s) {
    const base = CFG.baseSwapMs;
    const min = CFG.minSwapMs;
    return Math.max(min, base / Math.max(0.35, s));
  }

  function speedToFadeMs(s) {
    const base = CFG.baseFadeMs;
    const min = CFG.minFadeMs;
    const ms = Math.max(min, base / Math.max(0.35, s));
    return Math.min(ms, speedToSwapMs(s) * 0.92);
  }

  function renderBlend(t01) {
    const w = 0.5 - 0.5 * Math.cos(2 * Math.PI * t01);
    const wb = smoothstep(w);
    const wa = 1 - wb;

    const a = clamp(CFG.minAlpha + wa * (CFG.maxAlpha - CFG.minAlpha), 0, 1);
    const b = clamp(CFG.minAlpha + wb * (CFG.maxAlpha - CFG.minAlpha), 0, 1);

    img1.style.opacity = String(a);
    img2.style.opacity = String(b);
  }

  let lastTs = performance.now();

  function tick(ts) {
    const dt = Math.min(0.05, Math.max(0.001, (ts - lastTs) / 1000));
    lastTs = ts;

    const k = targetSpeed > speed ? CFG.attack : CFG.release;
    speed += (targetSpeed - speed) * (1 - Math.pow(1 - k, dt * 60));

    const swapMs = speedToSwapMs(speed);
    const fadeMs = speedToFadeMs(speed);
    setFadeMs(fadeMs);

    const phaseInc = dt / (swapMs / 1000);
    phase = (phase + phaseInc) % 1;

    renderBlend(phase);

    requestAnimationFrame(tick);
  }

  img1.style.opacity = "0.7";
  img2.style.opacity = "0.3";
  requestAnimationFrame(tick);

  // ---------------------------
  // 5) MIC request (button + gesture)
  // ---------------------------
  async function requestMic() {
    try {
      setBadge("Mic: requesting…");

      const stream = await navigator.mediaDevices.getUserMedia({
        audio: {
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true,
        },
      });

      setBadge("Mic: granted");
      audioReady = true;

      if (micBtn) {
        micBtn.textContent = "Microphone enabled";
        micBtn.disabled = true;
        micBtn.style.opacity = "0.65";
      }

      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      const ctx = new AudioCtx();
      if (ctx.state === "suspended") {
        try { await ctx.resume(); } catch (_) {}
      }

      const src = ctx.createMediaStreamSource(stream);
      const analyser = ctx.createAnalyser();
      analyser.fftSize = 1024;
      analyser.smoothingTimeConstant = 0.85;

      src.connect(analyser);

      const buf = new Uint8Array(analyser.fftSize);

      function computeEnergy() {
        analyser.getByteTimeDomainData(buf);
        let sum = 0;
        for (let i = 0; i < buf.length; i++) {
          const v = (buf[i] - 128) / 128;
          sum += v * v;
        }
        const rms = Math.sqrt(sum / buf.length);

        let x = Math.max(0, rms - CFG.noiseFloor) * CFG.audioGain;
        x = Math.pow(clamp(x, 0, 1), 1 / Math.max(0.6, CFG.curve));
        x = clamp(x + CFG.idleBoost, 0, 1);
        return x;
      }

      const update = () => {
        if (!audioReady) return;

        const e = computeEnergy();
        targetSpeed = 1 + e * 3.0;

        const contrast = 1 + (e - CFG.idleBoost) * 0.08;
        const sat = 1 + (e - CFG.idleBoost) * 0.10;
        const filt = `contrast(${contrast.toFixed(3)}) saturate(${sat.toFixed(3)})`;
        img1.style.filter = filt;
        img2.style.filter = filt;

        setTimeout(update, 50);
      };
      update();

      stream.getTracks().forEach((t) => {
        t.addEventListener("ended", () => {
          audioReady = false;
          setBadge("Mic: ended");
          targetSpeed = 1;
          if (micBtn) {
            micBtn.textContent = "Enable microphone";
            micBtn.disabled = false;
            micBtn.style.opacity = "1";
          }
        });
      });

    } catch (err) {
      audioReady = false;
      setBadge("Mic: denied");
      targetSpeed = 1;
      // eslint-disable-next-line no-console
      console.warn("[orb] mic denied/unavailable:", err);
    }
  }

  // Button is the most reliable on Safari
  if (micBtn) {
    micBtn.addEventListener("click", () => requestMic(), { passive: true });
  }

  // Also allow "tap anywhere"
  let micRequested = false;
  const onFirstGesture = () => {
    if (micRequested) return;
    micRequested = true;
    requestMic();
    window.removeEventListener("pointerdown", onFirstGesture, true);
    window.removeEventListener("touchstart", onFirstGesture, true);
    window.removeEventListener("mousedown", onFirstGesture, true);
    window.removeEventListener("keydown", onFirstGesture, true);
  };
  window.addEventListener("pointerdown", onFirstGesture, true);
  window.addEventListener("touchstart", onFirstGesture, true);
  window.addEventListener("mousedown", onFirstGesture, true);
  window.addEventListener("keydown", onFirstGesture, true);

  // Permissions API: if already granted, auto-start
  if (navigator.permissions && navigator.permissions.query) {
    navigator.permissions.query({ name: "microphone" }).then((p) => {
      if (p.state === "granted") {
        requestMic();
      } else {
        setBadge("Mic: tap to enable");
      }
      p.onchange = () => {
        if (p.state === "granted") requestMic();
      };
    }).catch(() => setBadge("Mic: tap to enable"));
  } else {
    setBadge("Mic: tap to enable");
  }

  // Debug
  window.__CSSSTUDIO_ORB__ = {
    CFG,
    set(k, v) { if (k in CFG) CFG[k] = v; },
    get() { return { ...CFG }; },
  };
})();
