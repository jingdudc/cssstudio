// settings-panel.js
import { SETTINGS_SCHEMA } from './settings-schema.js';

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
function setAt(obj, path, value) {
  const parts = String(path).split('.');
  let cur = obj;
  for (let i = 0; i < parts.length - 1; i++) {
    const p = parts[i];
    if (!cur[p] || typeof cur[p] !== 'object') cur[p] = {};
    cur = cur[p];
  }
  cur[parts[parts.length - 1]] = value;
}

function clampString(s, maxLen) {
  s = String(s ?? '');
  if (maxLen && s.length > maxLen) return s.slice(0, maxLen);
  return s;
}

function coerceValue(field, raw) {
  switch (field.type) {
    case 'toggle': return !!raw;
    case 'range': return Number(raw);
    case 'select': return String(raw);
    case 'color': return String(raw);
    case 'textarea':
    case 'text':
    default: return String(raw ?? '');
  }
}

function inputForField(field, value, onChange) {
  const v = value;

  if (field.type === 'toggle') {
    const input = el('input', { type: 'checkbox' });
    input.checked = !!v;
    input.addEventListener('change', () => onChange(input.checked));
    return input;
  }

  if (field.type === 'range') {
    const wrap = el('div', { class: 'csss-range' });
    const input = el('input', { type: 'range', min: field.min, max: field.max, step: field.step ?? 1 });
    const readout = el('span', { class: 'csss-range-readout', text: String(v ?? '') });

    input.value = String(v ?? '');
    const upd = () => {
      readout.textContent = `${input.value}${field.unit ? ' ' + field.unit : ''}`;
      onChange(Number(input.value));
    };
    input.addEventListener('input', upd);

    wrap.appendChild(input);
    wrap.appendChild(readout);
    return wrap;
  }

  if (field.type === 'select') {
    const input = el('select');
    for (const opt of field.options || []) {
      const o = el('option', { value: opt.value, text: opt.label });
      input.appendChild(o);
    }
    input.value = String(v ?? '');
    input.addEventListener('change', () => onChange(input.value));
    return input;
  }

  if (field.type === 'textarea') {
    const input = el('textarea', { rows: field.rows || 3 });
    input.value = String(v ?? '');
    input.addEventListener('input', () => onChange(clampString(input.value, field.maxLen)));
    return input;
  }

  if (field.type === 'color') {
    const input = el('input', { type: 'color' });
    input.value = String(v ?? '#00ff3a');
    input.addEventListener('input', () => onChange(input.value));
    return input;
  }

  // text
  const input = el('input', { type: 'text', placeholder: field.placeholder || '' });
  input.value = String(v ?? '');
  input.addEventListener('input', () => onChange(clampString(input.value, field.maxLen)));
  return input;
}

async function apiGetMe() {
  const r = await fetch('/api/me', { credentials: 'include' });
  return await r.json();
}

async function apiSaveSettings(patch) {
  const r = await fetch('/api/me/settings', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    credentials: 'include',
    body: JSON.stringify(patch),
  });
  return await r.json();
}

export async function mountSettingsPanel(containerSelector = '#css-settings-panel') {
  const root = qs(containerSelector);
  if (!root) return;

  root.innerHTML = '';
  root.classList.add('csss-panel');

  const header = el('div', { class: 'csss-header' }, [
    el('div', { class: 'csss-title', text: 'Settings' }),
    el('div', { class: 'csss-status', id: 'csss-status', text: 'Loading…' }),
  ]);

  const body = el('div', { class: 'csss-body' });
  root.appendChild(header);
  root.appendChild(body);

  const me = await apiGetMe();
  let settings = me.settings || {};
  const statusEl = qs('#csss-status');
  statusEl.textContent = me.loggedIn ? 'Ready' : 'Login to edit settings';

  // local draft copy (we send patch only)
  let pendingPatch = {};
  let saveTimer = null;
  let inflight = false;

  function scheduleSave() {
    if (!me.loggedIn) return;
    if (saveTimer) clearTimeout(saveTimer);

    statusEl.textContent = 'Pending…';
    saveTimer = setTimeout(async () => {
      if (inflight) return;
      inflight = true;
      statusEl.textContent = 'Saving…';

      try {
        const resp = await apiSaveSettings(pendingPatch);
        if (resp && resp.ok) {
          settings = resp.settings || settings;
          pendingPatch = {};
          statusEl.textContent = 'Saved ✓';
        } else {
          statusEl.textContent = 'Save failed';
        }
      } catch (e) {
        statusEl.textContent = 'Save error';
      } finally {
        inflight = false;
      }
    }, 350);
  }

  function setValue(path, value) {
    // update live settings view
    setAt(settings, path, value);
    // accumulate patch (only send changed leaf)
    setAt(pendingPatch, path, value);
    scheduleSave();
  }

  function renderField(field) {
    const current = getAt(settings, field.path);
    const row = el('div', { class: 'csss-row' });

    const label = el('div', { class: 'csss-label' }, [
      el('div', { class: 'csss-label-text', text: field.label || field.path }),
      field.hint ? el('div', { class: 'csss-hint', text: field.hint }) : el('div'),
    ]);

    const control = el('div', { class: 'csss-control' });
    const input = inputForField(field, current, (val) => setValue(field.path, coerceValue(field, val)));
    control.appendChild(input);

    row.appendChild(label);
    row.appendChild(control);
    return row;
  }

  function renderGroup(groupField) {
    const box = el('div', { class: 'csss-subgroup' }, [
      el('div', { class: 'csss-subtitle', text: groupField.label || 'Group' })
    ]);
    for (const f of groupField.fields || []) box.appendChild(renderField(f));
    return box;
  }

  // sections
  for (const section of SETTINGS_SCHEMA) {
    const sec = el('div', { class: 'csss-section' });

    sec.appendChild(el('div', { class: 'csss-section-title', text: section.title || section.id }));
    if (section.description) sec.appendChild(el('div', { class: 'csss-section-desc', text: section.description }));

    for (const field of section.fields || []) {
      if (field.type === 'group') sec.appendChild(renderGroup(field));
      else sec.appendChild(renderField(field));
    }

    body.appendChild(sec);
  }
}

// Minimal CSS injection (so it looks decent without touching your UI baseline)
export function injectSettingsPanelCSS() {
  const css = `
  .csss-panel { font-family: system-ui, -apple-system, Segoe UI, Roboto, Arial; }
  .csss-header { display:flex; justify-content:space-between; align-items:center; margin-bottom:12px; }
  .csss-title { font-weight:700; font-size:16px; }
  .csss-status { opacity:.75; font-size:12px; }
  .csss-body { display:flex; flex-direction:column; gap:16px; }
  .csss-section { border:1px solid rgba(255,255,255,.12); border-radius:12px; padding:12px; }
  .csss-section-title { font-weight:700; margin-bottom:4px; }
  .csss-section-desc { opacity:.7; font-size:12px; margin-bottom:10px; }
  .csss-row { display:grid; grid-template-columns: 1.2fr 1fr; gap:12px; padding:8px 0; border-top:1px solid rgba(255,255,255,.08); }
  .csss-row:first-of-type { border-top:none; }
  .csss-label-text { font-size:13px; }
  .csss-hint { opacity:.7; font-size:11px; margin-top:2px; }
  .csss-control input[type="text"], .csss-control textarea, .csss-control select {
    width:100%; padding:8px 10px; border-radius:10px; border:1px solid rgba(255,255,255,.14);
    background: rgba(0,0,0,.25); color: inherit;
  }
  .csss-control input[type="checkbox"] { transform: scale(1.15); }
  .csss-range { display:flex; align-items:center; gap:10px; }
  .csss-range input[type="range"] { flex:1; }
  .csss-range-readout { opacity:.75; font-size:12px; min-width:80px; text-align:right; }
  .csss-subgroup { margin-top:10px; padding:10px; border-radius:10px; border:1px dashed rgba(255,255,255,.18); }
  .csss-subtitle { font-weight:650; font-size:13px; margin-bottom:6px; opacity:.9; }
  `;
  const style = document.createElement('style');
  style.textContent = css;
  document.head.appendChild(style);
}
