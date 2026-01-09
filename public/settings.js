async function cssFetchJson(url, opts) {
  const r = await fetch(url, Object.assign({ credentials: 'include' }, opts || {}));
  const t = await r.text();
  let j = null;
  try { j = JSON.parse(t); } catch {}
  return { ok: r.ok, status: r.status, text: t, json: j };
}

function safeBool(v) { return !!v; }
function safeNum(v, d) {
  const n = Number(v);
  return Number.isFinite(n) ? n : d;
}

async function mediaSettingsInit() {
  const me = await cssFetchJson('/api/me');
  const s = (me.json && me.json.settings) ? me.json.settings : {};
  const m = s.media || {};

  const autoplay = safeBool(m.autoplay);
  const on = m.autoplayOn || {};
  const url = String(m.playlistUrl || '');
  const vol = safeNum(m.volume, 0.6);

  document.getElementById('mediaAutoplay').checked = autoplay;
  document.getElementById('mediaAutoplayHome').checked = safeBool(on.home);
  document.getElementById('mediaAutoplayWorks').checked = safeBool(on.works);
  document.getElementById('mediaPlaylistUrl').value = url;
  document.getElementById('mediaVolume').value = String(vol);

  document.getElementById('mediaSaveBtn').onclick = async () => {
    const payload = {
      media: {
        autoplay: document.getElementById('mediaAutoplay').checked,
        autoplayOn: {
          home: document.getElementById('mediaAutoplayHome').checked,
          works: document.getElementById('mediaAutoplayWorks').checked
        },
        playlistUrl: String(document.getElementById('mediaPlaylistUrl').value || '').trim(),
        volume: safeNum(document.getElementById('mediaVolume').value, 0.6)
      }
    };

    const msg = document.getElementById('mediaSaveMsg');
    msg.textContent = 'Saving...';

    const resp = await cssFetchJson('/api/me/settings', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload)
    });

    if (resp.ok && resp.json && resp.json.ok) {
      msg.textContent = 'Saved ✓';
      setTimeout(() => (msg.textContent = ''), 1200);
    } else {
      msg.textContent = 'Failed (login required?)';
    }
  };
}

// 在你的 Settings 面板打开时调用一次
mediaSettingsInit();
