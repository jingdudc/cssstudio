async function jget(url) {
  const r = await fetch(url, { credentials: "include" });
  const t = await r.text();
  let js = null;
  try { js = JSON.parse(t); } catch {}
  return { ok: r.ok, status: r.status, json: js, text: t };
}

async function jpost(url, body) {
  const r = await fetch(url, {
    method: "POST",
    credentials: "include",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body || {})
  });
  const t = await r.text();
  let js = null;
  try { js = JSON.parse(t); } catch {}
  return { ok: r.ok, status: r.status, json: js, text: t };
}

function fmtTime(sec) {
  if (!sec && sec !== 0) return "";
  const m = Math.floor(sec / 60);
  const s = Math.floor(sec % 60);
  return `${m}:${String(s).padStart(2,"0")}`;
}

const grid = document.getElementById("grid");
const mask = document.getElementById("mask");
const detail = document.getElementById("detail");
document.getElementById("closeBtn").onclick = () => mask.classList.remove("on");
mask.onclick = (e) => { if (e.target === mask) mask.classList.remove("on"); };

function cardHtml(w) {
  const tags = (w.tags || []).slice(0, 6).map(x => `<span class="tag">${x}</span>`).join("");
  const likeText = w.liked ? "Unlike" : "Like";
  return `
    <div class="card" data-id="${w.id}">
      <div class="title">${w.title}</div>
      <div class="meta">
        <span>${w.kind.toUpperCase()}</span>
        <span>${fmtTime(w.durationSec)}</span>
        <span>${new Date(w.createdAt).toLocaleDateString()}</span>
      </div>
      <div class="tags">${tags}</div>
      <div class="row">
        <button class="secondary" data-act="open">Open</button>
        <button data-act="like">${likeText}</button>
      </div>
    </div>
  `;
}

function render(list) {
  grid.innerHTML = list.map(cardHtml).join("");
  grid.querySelectorAll("button").forEach(btn => {
    btn.onclick = async (e) => {
      const act = btn.getAttribute("data-act");
      const card = btn.closest(".card");
      const id = card.getAttribute("data-id");

      if (act === "open") {
        const r = await jget(`/api/works/${encodeURIComponent(id)}`);
        if (!r.ok) return alert(`Open failed: ${r.status}`);
        const w = r.json.work;
        mask.classList.add("on");
        detail.innerHTML = `
          <h2>${w.title}</h2>
          <div class="kv">Type: ${w.kind} · Duration: ${fmtTime(w.durationSec)} · ${new Date(w.createdAt).toLocaleString()}</div>
          <div class="desc">${(w.description || "").replace(/</g,"&lt;")}</div>
          <div class="row" style="margin-top:14px">
            <button id="likeBtn">${w.liked ? "Unlike" : "Like"}</button>
            <button class="secondary" id="copyBtn">Copy ID</button>
          </div>
        `;
        document.getElementById("copyBtn").onclick = async () => {
          await navigator.clipboard.writeText(w.id);
          alert("Copied work id: " + w.id);
        };
        document.getElementById("likeBtn").onclick = async () => {
          const rr = await jpost(`/api/works/${encodeURIComponent(w.id)}/like`);
          if (rr.status === 401) return alert("Please login first, then Like.");
          if (!rr.ok) return alert(`Like failed: ${rr.status}`);
          await boot(); // refresh list + detail
          mask.classList.remove("on");
        };
        return;
      }

      if (act === "like") {
        btn.disabled = true;
        const rr = await jpost(`/api/works/${encodeURIComponent(id)}/like`);
        btn.disabled = false;
        if (rr.status === 401) return alert("Please login first, then Like.");
        if (!rr.ok) return alert(`Like failed: ${rr.status}`);
        await boot();
      }
    };
  });
}

async function boot() {
  const r = await jget("/api/works");
  if (!r.ok) {
    grid.innerHTML = `<div class="hint">Failed to load works (${r.status}).</div>`;
    return;
  }
  render(r.json.works || []);
}

boot();
