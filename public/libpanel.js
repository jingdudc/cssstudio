(function () {
  const panel = document.getElementById('css-lib-panel');
  const body = document.getElementById('css-lib-body');
  const btnToggle = document.getElementById('css-lib-toggle');
  const btnRefresh = document.getElementById('css-lib-refresh');
  const listEl = document.getElementById('css-lib-playlists');
  const inpName = document.getElementById('css-lib-new-name');
  const btnCreate = document.getElementById('css-lib-create');

  const LS_KEY = 'css_lib_panel_hidden';

  function setHidden(h) {
    if (h) {
      body.style.display = 'none';
      btnToggle.textContent = 'Show';
      localStorage.setItem(LS_KEY, '1');
    } else {
      body.style.display = '';
      btnToggle.textContent = 'Hide';
      localStorage.removeItem(LS_KEY);
    }
  }

  async function api(url, opts) {
    const r = await fetch(url, Object.assign({ credentials: 'include' }, opts || {}));
    const ct = (r.headers.get('content-type') || '').toLowerCase();
    const j = ct.includes('application/json') ? await r.json() : { ok: false, error: 'non_json' };
    if (!r.ok || !j.ok) {
      const msg = (j && (j.error || j.message)) ? (j.error || j.message) : ('HTTP ' + r.status);
      throw new Error(msg);
    }
    return j;
  }

  async function loadPlaylists() {
    //listEl.innerHTML = '<div style="opacity:0.8;">Loading…</div>';
    listEl.innerHTML = `
  <div style="display:flex; align-items:center; justify-content:space-between; gap:10px; margin-bottom:8px;">
    <div style="opacity:0.9; font-size:13px;">Autoplay</div>
    <div style="display:flex; gap:8px; align-items:center;">
      <button id="css-ap-toggle" style="cursor:pointer; padding:6px 10px; border-radius:10px;
        border:1px solid rgba(255,255,255,0.18); background:rgba(255,255,255,0.06); color:#fff;">
        …
      </button>
      <select id="css-ap-src" style="padding:6px 8px; border-radius:10px; border:1px solid rgba(255,255,255,0.18);
        background:rgba(0,0,0,0.25); color:#fff; outline:none;">
        <option value="liked">Liked</option>
        <option value="playlist">Playlist</option>
      </select>
      <button id="css-ap-playnow" style="cursor:pointer; padding:6px 10px; border-radius:10px;
        border:1px solid rgba(255,255,255,0.18); background:rgba(255,255,255,0.06); color:#fff;">
        ▶
      </button>
    </div>
  </div>
  <div style="opacity:0.9; font-size:13px;">Playlists</div>
`;
    try {
      // wire autoplay controls (if autoplay.js loaded)
setTimeout(() => {
  const ap = window.cssAutoplay;
  const btn = document.getElementById('css-ap-toggle');
  const sel = document.getElementById('css-ap-src');
  const playNow = document.getElementById('css-ap-playnow');
  if (!btn || !sel || !playNow) return;

  function paint() {
    const on = ap ? !!ap.enabled : false;
    btn.textContent = on ? 'On' : 'Off';
    sel.value = ap ? ap.sourceType : 'liked';
    playNow.style.opacity = on ? '1' : '0.6';
  }

  btn.onclick = () => {
    if (!ap) return;
    ap.enabled = !ap.enabled;
    paint();
  };

  sel.onchange = () => {
    if (!ap) return;
    ap.sourceType = sel.value;
    paint();
  };

  playNow.onclick = () => {
    if (!ap) return;
    ap.playNow();
  };

  paint();
}, 0);
      const me = await api('/api/me');
      if (!me.loggedIn) {
        listEl.innerHTML = '<div style="opacity:0.85;">Please log in to manage playlists.</div>';
        return;
      }
      const j = await api('/api/library/playlists');
      const pls = j.playlists || [];
      if (!pls.length) {
        listEl.innerHTML = '<div style="opacity:0.85;">No playlists yet. Create one below.</div>';
        return;
      }
      listEl.innerHTML = '';
      pls.forEach(p => {
        const row = document.createElement('div');
        row.style.display = 'flex';
        row.style.alignItems = 'center';
        row.style.justifyContent = 'space-between';
        row.style.gap = '10px';
        row.style.padding = '8px 10px';
        row.style.border = '1px solid rgba(255,255,255,0.12)';
        row.style.borderRadius = '12px';
        row.style.background = 'rgba(0,0,0,0.18)';

        const left = document.createElement('div');
        left.innerHTML = `<div style="font-weight:650;">${escapeHtml(p.name || 'Playlist')}</div>
                          <div style="opacity:0.8; font-size:12px;">${Number(p.count || 0)} tracks</div>`;

        const btn = document.createElement('button');
        btn.textContent = 'Use';
        btn.style.cursor = 'pointer';
        btn.style.padding = '6px 10px';
        btn.style.borderRadius = '10px';
        btn.style.border = '1px solid rgba(255,255,255,0.18)';
        btn.style.background = 'rgba(255,255,255,0.06)';
        btn.style.color = '#fff';

        // Set as autoplay source (optional)
        btn.onclick = async () => {
          try {
            // best-effort: store preference locally first
            localStorage.setItem('css_autoplay_source_type', 'playlist');
            localStorage.setItem('css_autoplay_source_id', String(p.id || ''));
            toast('Set autoplay source: ' + (p.name || 'playlist'));
          } catch {}
        };

        row.appendChild(left);
        row.appendChild(btn);
        listEl.appendChild(row);
      });
    } catch (e) {
      listEl.innerHTML = `<div style="opacity:0.85;">Error: ${escapeHtml(String(e.message || e))}</div>`;
    }
  }

  async function createPlaylist() {
    const name = String(inpName.value || '').trim();
    if (!name) return toast('Please enter a name.');
    btnCreate.disabled = true;
    btnCreate.style.opacity = '0.7';
    try {
      await api('/api/library/playlists', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ name })
      });
      inpName.value = '';
      toast('Created.');
      await loadPlaylists();
    } catch (e) {
      toast('Create failed: ' + (e.message || e));
    } finally {
      btnCreate.disabled = false;
      btnCreate.style.opacity = '1';
    }
  }

  function toast(msg) {
    const t = document.createElement('div');
    t.textContent = msg;
    t.style.position = 'fixed';
    t.style.right = '16px';
    t.style.bottom = '360px';
    t.style.padding = '10px 12px';
    t.style.background = 'rgba(0,0,0,0.72)';
    t.style.border = '1px solid rgba(255,255,255,0.12)';
    t.style.borderRadius = '12px';
    t.style.color = '#fff';
    t.style.zIndex = 10000;
    document.body.appendChild(t);
    setTimeout(() => t.remove(), 1400);
  }

  function escapeHtml(s) {
    return String(s).replace(/[&<>"']/g, c => ({
      '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
    }[c]));
  }

  // Expose globals for Works cards (A7 core)
  window.cssLikeTrack = async function (track) {
    try {
      await api('/api/library/liked', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ add: track })
      });
      toast('Liked ❤️');
      return true;
    } catch (e) {
      toast('Like failed: ' + (e.message || e));
      return false;
    }
  };

  window.cssAddToPlaylist = async function (playlistId, track) {
    try {
      await api('/api/library/playlists/' + encodeURIComponent(String(playlistId)) + '/add', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ track })
      });
      toast('Added ➕');
      return true;
    } catch (e) {
      toast('Add failed: ' + (e.message || e));
      return false;
    }
  };

  // Wire UI
  btnToggle.onclick = () => setHidden(body.style.display !== 'none' ? true : false);
  btnRefresh.onclick = () => loadPlaylists();
  btnCreate.onclick = () => createPlaylist();
  inpName.addEventListener('keydown', (e) => {
    if (e.key === 'Enter') createPlaylist();
  });

  // Init hidden state + load
  setHidden(localStorage.getItem(LS_KEY) === '1');
  loadPlaylists();
})();
