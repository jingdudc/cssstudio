(function () {
  const audio = document.getElementById('css-audio');
  if (!audio) return;

  // ---- keys (local) ----
  const K = {
    asked: 'css_autoplay_asked',
    enabled: 'css_autoplay_enabled',                 // '1' or '0'
    srcType: 'css_autoplay_source_type',             // 'liked' | 'playlist'
    srcId: 'css_autoplay_source_id',                 // playlist id
    lastTrackId: 'css_autoplay_last_track_id'
  };

  // ---- tiny helpers ----
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));

  function getFlag(key, def) {
    const v = localStorage.getItem(key);
    if (v === '1') return true;
    if (v === '0') return false;
    return def;
  }

  function setFlag(key, val) {
    localStorage.setItem(key, val ? '1' : '0');
  }

  async function api(url, opts) {
    const r = await fetch(url, Object.assign({ credentials: 'include' }, opts || {}));
    const ct = (r.headers.get('content-type') || '').toLowerCase();
    const j = ct.includes('application/json') ? await r.json() : { ok: false, error: 'non_json' };
    if (!r.ok || !j.ok) throw new Error((j && (j.error || j.message)) || ('HTTP ' + r.status));
    return j;
  }

  function escapeHtml(s) {
    return String(s).replace(/[&<>"']/g, c => ({
      '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
    }[c]));
  }

  function toast(msg) {
    const t = document.createElement('div');
    t.textContent = msg;
    t.style.position = 'fixed';
    t.style.left = '50%';
    t.style.bottom = '20px';
    t.style.transform = 'translateX(-50%)';
    t.style.padding = '10px 12px';
    t.style.background = 'rgba(0,0,0,0.72)';
    t.style.border = '1px solid rgba(255,255,255,0.12)';
    t.style.borderRadius = '12px';
    t.style.color = '#fff';
    t.style.font = '14px/1.3 system-ui, -apple-system, Segoe UI, Roboto';
    t.style.zIndex = 10000;
    document.body.appendChild(t);
    setTimeout(() => t.remove(), 1400);
  }

  // ---- choose one track from liked or playlist ----
  async function pickTrack() {
    const srcType = (localStorage.getItem(K.srcType) || 'liked').toLowerCase();
    if (srcType === 'playlist') {
      const pid = localStorage.getItem(K.srcId) || '';
      if (!pid) return null;
      const j = await api('/api/library/playlists/' + encodeURIComponent(pid));
      const tracks = (j.playlist && j.playlist.tracks) ? j.playlist.tracks : [];
      if (!tracks.length) return null;
      return tracks[0]; // minimal: first track
    }

    // liked
    const j = await api('/api/library/liked');
    const tracks = j.tracks || [];
    if (!tracks.length) return null;
    return tracks[0];
  }

  async function tryPlayOnce() {
    // only when user explicitly enabled
    if (!getFlag(K.enabled, false)) return;

    // must be logged in to fetch library
    const me = await api('/api/me');
    if (!me.loggedIn) return;

    const tr = await pickTrack();
    if (!tr || !tr.url) {
      toast('Autoplay: no track found.');
      return;
    }

    // avoid replaying same track endlessly across reload
    const last = localStorage.getItem(K.lastTrackId) || '';
    if (last && tr.id && last === String(tr.id)) {
      // still okay, but don't spam; just return
      return;
    }

    audio.src = tr.url;
    audio.volume = 0.9;

    try {
      await audio.play();
      localStorage.setItem(K.lastTrackId, String(tr.id || ''));
      toast('Playing: ' + (tr.title ? tr.title : 'track'));
    } catch (e) {
      // Browser policy: user gesture needed — but user already chose enable,
      // still can fail if reload without gesture. We'll show a “Tap to play”.
      showTapToPlay(tr);
    }
  }

  function showTapToPlay(tr) {
    const box = document.createElement('div');
    box.id = 'css-autoplay-cta';
    box.style.position = 'fixed';
    box.style.left = '50%';
    box.style.bottom = '78px';
    box.style.transform = 'translateX(-50%)';
    box.style.width = 'min(520px, calc(100vw - 24px))';
    box.style.background = 'rgba(0,0,0,0.62)';
    box.style.border = '1px solid rgba(255,255,255,0.14)';
    box.style.borderRadius = '16px';
    box.style.padding = '12px';
    box.style.color = '#fff';
    box.style.font = '14px/1.35 system-ui, -apple-system, Segoe UI, Roboto';
    box.style.zIndex = 10000;

    box.innerHTML = `
      <div style="display:flex; align-items:center; justify-content:space-between; gap:10px;">
        <div>
          <div style="font-weight:700;">Tap to play</div>
          <div style="opacity:0.85; font-size:12px; margin-top:2px;">${escapeHtml(tr.title || 'Your track')}</div>
        </div>
        <div style="display:flex; gap:8px;">
          <button id="css-ap-play" style="cursor:pointer; padding:8px 10px; border-radius:12px;
            border:1px solid rgba(255,255,255,0.18); background:rgba(255,255,255,0.06); color:#fff;">Play</button>
          <button id="css-ap-off" style="cursor:pointer; padding:8px 10px; border-radius:12px;
            border:1px solid rgba(255,255,255,0.18); background:rgba(255,255,255,0.02); color:#fff;">Disable</button>
        </div>
      </div>
    `;

    document.body.appendChild(box);

    document.getElementById('css-ap-play').onclick = async () => {
      try {
        await audio.play();
        localStorage.setItem(K.lastTrackId, String(tr.id || ''));
        box.remove();
      } catch (e) {
        toast('Play blocked by browser.');
      }
    };
    document.getElementById('css-ap-off').onclick = () => {
      setFlag(K.enabled, false);
      box.remove();
      toast('Autoplay disabled.');
    };
  }

  // ---- first-time prompt (user choice) ----
  function showFirstTimePrompt() {
    const overlay = document.createElement('div');
    overlay.id = 'css-autoplay-prompt';
    overlay.style.position = 'fixed';
    overlay.style.inset = '0';
    overlay.style.background = 'rgba(0,0,0,0.35)';
    overlay.style.backdropFilter = 'blur(6px)';
    overlay.style.zIndex = 10000;
    overlay.style.display = 'flex';
    overlay.style.alignItems = 'center';
    overlay.style.justifyContent = 'center';
    overlay.style.padding = '18px';

    const card = document.createElement('div');
    card.style.width = 'min(520px, 100%)';
    card.style.background = 'rgba(0,0,0,0.62)';
    card.style.border = '1px solid rgba(255,255,255,0.14)';
    card.style.borderRadius = '18px';
    card.style.padding = '14px';
    card.style.color = '#fff';
    card.style.font = '14px/1.35 system-ui, -apple-system, Segoe UI, Roboto';

    card.innerHTML = `
      <div style="font-weight:800; font-size:16px;">Autoplay?</div>
      <div style="opacity:0.9; margin-top:6px;">
        You can let CSS Studio play your liked tracks / playlist automatically.
        You can change this anytime.
      </div>
      <div style="margin-top:12px; display:flex; gap:10px; justify-content:flex-end; flex-wrap:wrap;">
        <button id="css-ap-no" style="cursor:pointer; padding:10px 12px; border-radius:14px;
          border:1px solid rgba(255,255,255,0.18); background:rgba(255,255,255,0.02); color:#fff;">
          Not now
        </button>
        <button id="css-ap-yes" style="cursor:pointer; padding:10px 12px; border-radius:14px;
          border:1px solid rgba(255,255,255,0.18); background:rgba(255,255,255,0.08); color:#fff;">
          Enable autoplay
        </button>
      </div>
    `;

    overlay.appendChild(card);
    document.body.appendChild(overlay);

    document.getElementById('css-ap-no').onclick = () => {
      localStorage.setItem(K.asked, '1');
      setFlag(K.enabled, false);
      overlay.remove();
      toast('Autoplay stays off.');
    };

    document.getElementById('css-ap-yes').onclick = async () => {
      localStorage.setItem(K.asked, '1');
      setFlag(K.enabled, true);

      // default source: liked
      if (!localStorage.getItem(K.srcType)) localStorage.setItem(K.srcType, 'liked');

      overlay.remove();
      toast('Autoplay enabled.');
      // try play now (has a gesture)
      try {
        await tryPlayOnce();
      } catch {}
    };
  }

  // ---- expose settings hooks for Library Panel ----
  window.cssAutoplay = {
    get enabled() { return getFlag(K.enabled, false); },
    set enabled(v) { setFlag(K.enabled, !!v); },
    get sourceType() { return (localStorage.getItem(K.srcType) || 'liked'); },
    set sourceType(v) { localStorage.setItem(K.srcType, (v === 'playlist') ? 'playlist' : 'liked'); },
    get sourceId() { return localStorage.getItem(K.srcId) || ''; },
    set sourceId(v) { localStorage.setItem(K.srcId, String(v || '')); },
    playNow: () => tryPlayOnce().catch(() => {})
  };

  // ---- init ----
  (async () => {
    // Only ask once
    const asked = localStorage.getItem(K.asked) === '1';
    if (!asked) {
      // If user not logged in, still can ask, but autoplay will no-op until login.
      showFirstTimePrompt();
      return;
    }

    // Not first time: attempt autoplay quietly
    await sleep(300);
    try {
      await tryPlayOnce();
    } catch {}
  })();
})();
