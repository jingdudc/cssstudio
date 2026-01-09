// player.js — CSS Studio mini player (front-end only)
// Reads user settings from /api/me, respects autoplay policy, never forces playback.

function qs(sel, root = document) { return root.querySelector(sel); }
function el(tag, props = {}, children = []) {
  const n = document.createElement(tag);
  for (const k of Object.keys(props)) {
    if (k === 'class') n.className = props[k];
    else if (k === 'text') n.textContent = props[k];
    else if (k.startsWith('on') && typeof props[k] === 'function') n.addEventListener(k.slice(2).toLowerCase(), props[k]);
    else n.setAttribute(k, props[k]);
  }
  for (const c of children) n.appendChild(c);
  return n;
}

function getAt(obj, path) {
  const parts = String(path).split('.');
  let cur = obj;
  for (const p of parts) {
    if (!cur || typeof cur !== 'object') return undefined;
    cur = cur[p];
  }
  return cur;
}

function now() { return Date.now(); }

async function apiMe() {
  const r = await fetch('/api/me', { credentials: 'include' });
  return await r.json();
}

// ---- simple in-memory playlist (you can later replace with real Works/Playlist APIs) ----
async function resolveSourceRemote(settings) {
  const srcType = getAt(settings, 'playback.autoplay.source.type') || 'none';
  const srcId = String(getAt(settings, 'playback.autoplay.source.id') || '');

  if (srcType === 'none') return { mode: 'none', list: [] };

  // Liked
  if (srcType === 'liked') {
    const r = await fetch('/api/library/liked', { credentials: 'include' });
    const j = await r.json();
    const list = (j.liked || []).map(x => ({ id: x.id, title: x.title, url: x.url }));
    return { mode: 'liked', list };
  }

  // Playlist
  if (srcType === 'playlist') {
    if (!srcId) return { mode: 'playlist', list: [] };
    const r = await fetch('/api/library/playlists/' + encodeURIComponent(srcId), { credentials: 'include' });
    const j = await r.json();
    const tracks = (j.playlist && j.playlist.tracks) ? j.playlist.tracks : [];
    const list = tracks.map(x => ({ id: x.id, title: x.title, url: x.url }));
    return { mode: 'playlist', list };
  }

  // Track: treat srcId as trackId inside liked/tracks (best-effort)
  if (srcType === 'track') {
    // simple: try liked and pick matching
    const r = await fetch('/api/library/liked', { credentials: 'include' });
    const j = await r.json();
    const liked = j.liked || [];
    const hit = liked.find(x => x && x.id === srcId) || liked[0];
    const list = hit ? [{ id: hit.id, title: hit.title, url: hit.url }] : [];
    return { mode: 'track', list };
  }

  // featured placeholder
  return { mode: srcType, list: [] };
}

// ---- local persistence ----
const LS_KEY = 'cssstudio.player.v1';
function loadLocal() {
  try { return JSON.parse(localStorage.getItem(LS_KEY) || '{}') || {}; } catch { return {}; }
}
function saveLocal(obj) {
  try { localStorage.setItem(LS_KEY, JSON.stringify(obj || {})); } catch {}
}

// ---- fade-in helper ----
async function fadeIn(audio, targetVol, ms) {
  targetVol = Math.max(0, Math.min(1, Number(targetVol)));
  ms = Math.max(0, Number(ms) || 0);

  if (!ms) { audio.volume = targetVol; return; }

  const start = now();
  const startVol = 0;
  audio.volume = startVol;

  return new Promise(resolve => {
    const tick = () => {
      const t = now() - start;
      const p = Math.min(1, t / ms);
      audio.volume = startVol + (targetVol - startVol) * p;
      if (p >= 1) return resolve();
      requestAnimationFrame(tick);
    };
    tick();
  });
}

// ---- UI ----
function injectPlayerCSS() {
  const css = `
  .cssp-wrap {
    position: fixed;
    left: 14px; right: 14px; bottom: 14px;
    z-index: 9999;
    pointer-events: none;
    font-family: system-ui, -apple-system, Segoe UI, Roboto, Arial;
  }
  .cssp {
    pointer-events: auto;
    display: grid;
    grid-template-columns: 1fr auto auto auto;
    gap: 10px;
    align-items: center;
    padding: 10px 12px;
    border-radius: 14px;
    border: 1px solid rgba(255,255,255,.14);
    background: rgba(0,0,0,.40);
    backdrop-filter: blur(10px);
  }
  .cssp.hidden { display:none; }
  .cssp-title { font-size: 12px; opacity: .92; white-space: nowrap; overflow:hidden; text-overflow: ellipsis; }
  .cssp-sub { font-size: 11px; opacity: .65; margin-top: 2px; }
  .cssp-btn {
    border: 1px solid rgba(255,255,255,.18);
    background: rgba(255,255,255,.06);
    color: inherit;
    border-radius: 12px;
    padding: 8px 10px;
    font-size: 12px;
    cursor: pointer;
  }
  .cssp-btn:active { transform: translateY(1px); }
  .cssp-mini {
    display:flex; flex-direction:column;
    min-width: 0;
  }
  .cssp-pill {
    pointer-events: auto;
    display:inline-flex;
    gap:8px;
    align-items:center;
    padding: 8px 10px;
    border-radius: 999px;
    border: 1px solid rgba(255,255,255,.16);
    background: rgba(0,0,0,.45);
    backdrop-filter: blur(10px);
    width: fit-content;
  }
  .cssp-pill.hidden { display:none; }
  .cssp-pill span { font-size: 12px; opacity: .92; }
  `;
  const s = document.createElement('style');
  s.textContent = css;
  document.head.appendChild(s);
}

function createUI() {
  injectPlayerCSS();

  const wrap = el('div', { class: 'cssp-wrap' });

  const title = el('div', { class: 'cssp-title', text: 'Player' });
  const sub = el('div', { class: 'cssp-sub', text: 'Idle' });
  const left = el('div', { class: 'cssp-mini' }, [title, sub]);

  const btnPrev = el('button', { class: 'cssp-btn', text: '⟵', title: 'Prev' });
  const btnPlay = el('button', { class: 'cssp-btn', text: 'Play', title: 'Play/Pause' });
  const btnNext = el('button', { class: 'cssp-btn', text: '⟶', title: 'Next' });
  const btnHide = el('button', { class: 'cssp-btn', text: 'Hide', title: 'Hide player' });

  const bar = el('div', { class: 'cssp' }, [left, btnPrev, btnPlay, btnNext]);
  bar.appendChild(btnHide);

  // autoplay unblock pill
  const pill = el('div', { class: 'cssp-pill hidden' }, [
    el('span', { text: 'Tap to enable audio' }),
    el('button', { class: 'cssp-btn', text: 'Enable' }),
  ]);

  wrap.appendChild(bar);
  wrap.appendChild(pill);
  document.body.appendChild(wrap);

  return { bar, pill, title, sub, btnPrev, btnPlay, btnNext, btnHide, pillBtn: pill.querySelector('button') };
}

// ---- main ----
export async function bootPlayer({ mount = true } = {}) {
  const me = await apiMe();
  const settings = me.settings || {};

  const playbackEnabled = !!getAt(settings, 'playback.enabled');
  const playerUI = String(getAt(settings, 'playback.player.ui') || 'mini');
  const showNowPlaying = getAt(settings, 'playback.player.showNowPlaying') !== false;

  if (!mount || !playbackEnabled || playerUI === 'off') {
    return { ok: true, mounted: false, reason: 'disabled' };
  }

  const ui = createUI();
  if (!showNowPlaying) ui.bar.classList.add('hidden'); // allow fully hidden if user wants

  const audio = new Audio();
  audio.preload = 'auto';
  audio.crossOrigin = 'anonymous';

//  let list = resolveSource(settings).list || [];
    const resolved = await resolveSourceRemote(settings);
    let list = resolved.list || [];
    let idx = 0;

  const local = loadLocal();
  const resume = !!getAt(settings, 'playback.autoplay.resumeLastPosition');
  const rememberChoice = getAt(settings, 'playback.autoplay.rememberUserChoice') !== false;

  // restore last track index if present
  if (rememberChoice && typeof local.lastIdx === 'number') idx = Math.max(0, Math.min(list.length - 1, local.lastIdx));

  function currentTrack() { return list[idx] || null; }

  function setStatus(t, s) {
    ui.title.textContent = t || 'Player';
    ui.sub.textContent = s || '';
  }

  function persist() {
    const cur = loadLocal();
    cur.lastIdx = idx;
    cur.lastTrackId = currentTrack()?.id || '';
    cur.lastTime = audio.currentTime || 0;
    saveLocal(cur);
  }

  async function loadTrack(i) {
    if (!list.length) {
      setStatus('Player', 'No source selected');
      return false;
    }
    idx = Math.max(0, Math.min(list.length - 1, i));
    const tr = currentTrack();
    audio.src = tr.url;

    setStatus(tr.title, 'Loaded');

    if (rememberChoice) persist();
    return true;
  }

  async function play({ userGesture = false } = {}) {
    if (!list.length) return;
    const vol = Number(getAt(settings, 'playback.autoplay.volume') ?? 0.8);
    const fadeMs = Number(getAt(settings, 'playback.autoplay.fadeInMs') ?? 600);

    // restore time if enabled
    if (resume && rememberChoice && local.lastTrackId === currentTrack()?.id && typeof local.lastTime === 'number') {
      try { audio.currentTime = Math.max(0, local.lastTime); } catch {}
    }

    try {
      // Try play
      await audio.play();
      ui.btnPlay.textContent = 'Pause';
      ui.pill.classList.add('hidden');
      setStatus(currentTrack()?.title || 'Player', 'Playing');

      // fade in AFTER play succeeds (mobile autoplay policy)
      await fadeIn(audio, vol, fadeMs);

      // mark unlocked
      if (userGesture) {
        const cur = loadLocal();
        cur.unlocked = true;
        saveLocal(cur);
      }
    } catch (e) {
      // Autoplay blocked
      ui.btnPlay.textContent = 'Play';
      setStatus(currentTrack()?.title || 'Player', 'Autoplay blocked');
      ui.pill.classList.remove('hidden');
    }
  }

  function pause() {
    audio.pause();
    ui.btnPlay.textContent = 'Play';
    setStatus(currentTrack()?.title || 'Player', 'Paused');
    persist();
  }

  function togglePlay() {
    if (audio.paused) play({ userGesture: true });
    else pause();
  }

  async function next() {
    if (!list.length) return;
    await loadTrack((idx + 1) % list.length);
    play({ userGesture: true });
  }

  async function prev() {
    if (!list.length) return;
    await loadTrack((idx - 1 + list.length) % list.length);
    play({ userGesture: true });
  }

  function hide() {
    ui.bar.classList.add('hidden');
    setStatus('Player', 'Hidden');
  }

  // UI events
  ui.btnPlay.addEventListener('click', togglePlay);
  ui.btnNext.addEventListener('click', next);
  ui.btnPrev.addEventListener('click', prev);
  ui.btnHide.addEventListener('click', hide);
  ui.pillBtn.addEventListener('click', () => play({ userGesture: true }));

  audio.addEventListener('timeupdate', () => {
    // persist occasionally
    if (rememberChoice && Math.floor(audio.currentTime) % 5 === 0) persist();
  });
  audio.addEventListener('ended', () => {
    // auto-next if autoplay enabled
    const auto = !!getAt(settings, 'playback.autoplay.enabled');
    if (auto) next();
    else setStatus(currentTrack()?.title || 'Player', 'Ended');
  });

  // init
  await loadTrack(idx);

  // Autoplay decision
  const autoEnabled = !!getAt(settings, 'playback.autoplay.enabled');
  const respectPolicy = getAt(settings, 'playback.autoplay.respectBrowserPolicy') !== false;

  // trigger conditions: home enter = true (we are on home now)
  const startOnHome = getAt(settings, 'playback.autoplay.startOn.homeEnter') !== false;

  // attempt autoplay only if enabled & trigger matches
  if (autoEnabled && startOnHome) {
    // if user previously unlocked, try quietly; else still try (will show pill if blocked)
    const unlocked = !!loadLocal().unlocked;
    if (!respectPolicy || unlocked) {
      play({ userGesture: false });
    } else {
      // try anyway; likely blocked -> pill
      play({ userGesture: false });
    }
  } else {
    setStatus(currentTrack()?.title || 'Player', 'Idle');
  }

  return { ok: true, mounted: true };
}
