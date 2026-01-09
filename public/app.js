/* CSS Studio public/app.js */
const $ = (q, el=document)=> el.querySelector(q);
const $$ = (q, el=document)=> Array.from(el.querySelectorAll(q));

const state = {
  me: null,
  panel: "home",
  menuOpen: false,
  langOpen: false,
  mic: { enabled:false, stream:null, amp:0, analyser:null, data:null },
  i18n: {
    lang: "en",
    popular: ["en","zh","es","fr","de","ja","ko","pt","it","hi"],
    all: [] // lazy, can be expanded later
  },
  announcements: []
};

function t(en, zh){
  const lang = state.i18n.lang;
  if(lang==="zh") return zh ?? en;
  return en;
}

async function api(path, opts={}){
  const r = await fetch(path, { credentials:"include", ...opts });
  const ct = (r.headers.get("content-type")||"").toLowerCase();
  const text = await r.text();
  const data = ct.includes("application/json") ? JSON.parse(text) : { ok:false, raw:text };
  if(!r.ok) throw new Error(data.error || text || ("HTTP "+r.status));
  return data;
}

function setPanel(p){
  state.panel = p || "home";
  state.menuOpen = false; // hide dropdown so it never covers panel
  state.langOpen = false;
  render();
  history.replaceState({}, "", p==="home" ? "/app" : `/app/${encodeURIComponent(p)}`);
}

function panelList(loggedIn){
  // logged in => show all panels; unauthed => only limited
  if(!loggedIn){
    return [
      {key:"home", label:t("Home","主页")},
      {key:"subscribe", label:t("Subscribe","订阅")},
      {key:"feedback", label:t("Feedback","反馈")},
      {key:"settings", label:t("Settings","设置")}
    ];
  }
  return [
    {key:"home", label:t("Home","主页")},
    {key:"feed", label:t("For You","为你推荐")},
    {key:"listen", label:t("Listen","听 / 音频")},
    {key:"watch", label:t("Watch","看 / 视频")},
    {key:"creator", label:t("Creator Console","创作台")},
    {key:"works", label:t("Works","作品中心")},
    {key:"subscribe", label:t("Subscribe","订阅")},
    {key:"feedback", label:t("Feedback","反馈")},
    {key:"settings", label:t("Settings","设置")}
  ];
}

function parsePanelFromUrl(){
  const m = location.pathname.match(/^\/app\/([^\/?#]+)$/);
  if(m) return decodeURIComponent(m[1]);
  return "home";
}

async function loadMe(){
  const me = await api("/api/me");
  state.me = me;
  state.i18n.lang = me?.settings?.uiLanguage || "en";
  // apply visual vars
  const v = me?.settings?.visuals || {};
  document.documentElement.style.setProperty("--aura-boost", String(v.auraBoost ?? 2.8));
  document.documentElement.style.setProperty("--logo-desktop-frac", String(v.logoDesktopWidthFrac ?? 0.20));
  document.documentElement.style.setProperty("--logo-mobile-frac", String(v.logoMobileWidthFrac ?? 0.33));
}

async function loadAnnouncements(){
  try{
    const r = await api("/api/announcements/active");
    state.announcements = r.announcements || [];
  }catch{
    state.announcements = [];
  }
}

function showMenuForSeconds(){
  state.menuOpen = true;
  render();
  setTimeout(()=>{ state.menuOpen=false; render(); }, 5000);
}

async function ensureMicPrompt(){
  // Friendly futuristic prompt: show always on home; actually request on click
  // Browsers require a user gesture, so we "prompt" but user must click.
  return;
}

async function enableMic(){
  try{
    if(state.mic.enabled) return;
    const stream = await navigator.mediaDevices.getUserMedia({ audio:true });
    const ctx = new (window.AudioContext || window.webkitAudioContext)();
    const src = ctx.createMediaStreamSource(stream);
    const analyser = ctx.createAnalyser();
    analyser.fftSize = 1024;
    src.connect(analyser);
    const data = new Uint8Array(analyser.frequencyBinCount);
    state.mic = { enabled:true, stream, analyser, data, amp:0 };

    const tick = ()=>{
      if(!state.mic.enabled) return;
      analyser.getByteFrequencyData(data);
      // RMS-ish + very sensitive mapping
      let sum=0;
      for(let i=0;i<data.length;i++) sum += data[i]*data[i];
      const rms = Math.sqrt(sum/data.length)/255;
      // boost low volume: sqrt + scaling
      let amp = Math.min(1, Math.sqrt(rms) * 2.2);
      // tiny noise gate
      if(amp < 0.03) amp = 0;
      state.mic.amp = amp;
      const auraEl = $(".logoAura");
      if(auraEl) auraEl.style.setProperty("--amp", String(amp));
      requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  }catch(e){
    alert(t("Microphone permission is required for voice-reactive UI.","需要麦克风权限以启用声控呼吸效果。"));
  }
}

function topbarHTML(){
  const loggedIn = !!state.me?.loggedIn;
  const user = state.me?.user;
  const isAdmin = !!state.me?.isAdmin;

  return `
  <div class="topbar">
    <div class="row" style="gap:10px;">
      <button class="pill menuBtn" id="menuBtn">${t("Menu","菜单")}</button>
      <button class="pill langBtn" id="langBtn">${t("Language","语言")}</button>
    </div>
    <div class="row" style="gap:10px;">
      ${loggedIn ? `
        <button class="pill userBtn" id="userBtn">
          ${user?.avatar_url ? `<img src="${user.avatar_url}" style="width:20px;height:20px;border-radius:99px;vertical-align:-4px;margin-right:8px;"/>` : ""}
          ${(user?.name || user?.email || "User")}
        </button>
      ` : `
        <button class="pill userBtn" id="loginBtn">${t("Login","登录")}</button>
      `}
    </div>
  </div>

  <div class="drop ${state.menuOpen ? "" : "hidden"}" id="menuDrop">
    ${panelList(loggedIn).map(p=>`<div class="item" data-panel="${p.key}">${p.label}</div>`).join("")}
    ${loggedIn && isAdmin ? `<div class="item" data-panel="admin_panels">${t("Admin: Panel Builder","管理员：面板生成器")}</div>` : ""}
  </div>

  <div class="drop ${state.langOpen ? "" : "hidden"}" style="left:auto;right:16px;" id="langDrop">
    ${(state.me?.settings?.i18n?.popular || state.i18n.popular).slice(0,10).map(code=>`
      <div class="item" data-lang="${code}">${code.toUpperCase()}</div>
    `).join("")}
    <div class="item" id="langToggleMore">${state.me?.settings?.i18n?.showAll ? t("Show Less","显示更少") : t("More","更多")}</div>
  </div>
  `;
}

function announcementHTML(){
  if(!state.announcements?.length) return "";
  // show first
  const a = state.announcements[0];
  const lang = state.i18n.lang;
  const text = (a.content_i18n?.[lang] || a.content_i18n?.en || "").slice(0, 500);
  const ends = new Date(a.ends_at).toLocaleString();
  return `
    <div class="noticeDock">
      <div class="noticeCard">
        <div class="noticeTitle">${t("Announcement","公告")}</div>
        <div class="noticeText">${escapeHtml(text).replace(/\n/g,"<br/>")}</div>
        <div class="noticeMeta">
          <span>${t("Auto-hide","自动隐藏")}:</span>
          <span>${ends}</span>
        </div>
      </div>
    </div>
  `;
}

function escapeHtml(s){
  return String(s).replace(/[&<>"']/g, m => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[m]));
}

function homePanel(){
  const loggedIn = !!state.me?.loggedIn;
  return `
    <div class="panel">
      <div class="centerHero">
        <div class="logoWrap logoAura" title="CSS Studio">
          <div class="css-glass">
            <div class="logoMain">${state.me?.settings?.site?.logoMainText || "CSS"}</div>
            <div class="logoSub">${state.me?.settings?.site?.logoSubText || "STUDIO"}</div>
          </div>
        </div>

        <div style="opacity:.86;text-align:center;max-width:720px">
          ${escapeHtml(state.me?.settings?.site?.tagline || "Say “CSS”, witness the miracle.")}
        </div>

        <div class="row" style="justify-content:center;">
          ${loggedIn ? `
            <button class="btn" id="btnMic">${t("Enable Microphone","启用麦克风")}</button>
            <button class="btn" id="btnLogout">${t("Logout","退出登录")}</button>
          ` : `
            <button class="btn" id="btnTapMenu">${t("Tap anywhere to open menu (5s)","点击主页任意处显示菜单5秒")}</button>
            <button class="btn" id="btnLoginGoogle">${t("Login with Google","Google登录")}</button>
            <button class="btn" id="btnLoginGithub">${t("Login with GitHub","GitHub登录")}</button>
            <button class="btn" id="btnLoginFacebook">${t("Login with Facebook","Facebook登录")}</button>
            <button class="btn" id="btnLoginWeChat">${t("Login with WeChat","微信登录")}</button>
          `}
        </div>

        ${!loggedIn ? `
          <div style="opacity:.78;font-size:12px;text-align:center;max-width:720px">
            ${t("Tip: browsers require a click to request microphone permission.","提示：浏览器需要用户点击后才可申请麦克风权限。")}
          </div>
        ` : ``}
      </div>
    </div>
  `;
}

function placeholderPanel(title, body){
  return `
    <div class="panel">
      <div class="panelTitle">${escapeHtml(title)}</div>
      <div style="opacity:.88;line-height:1.45">${body}</div>
    </div>
  `;
}

function worksPanel(){
  return `
    <div class="panel">
      <div class="panelTitle">${t("Works","作品中心")}</div>
      <div class="row">
        <button class="btn" id="btnRefreshWorks">${t("Refresh","刷新")}</button>
      </div>
      <div id="worksList" style="margin-top:10px;"></div>
    </div>
  `;
}

function creatorPanel(){
  // JingDian 10-section builder (11th wiki box)
  const sections = ["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"];
  return `
    <div class="panel">
      <div class="panelTitle">${t("Creator Console (JingDian 10)","创作台（京典十节）")}</div>
      <div class="grid">
        <input class="input" id="cTitle" placeholder="${t("Title","标题")}" />
        <div class="row">
          <input class="input" id="cStyle" placeholder="${t("Music Style (refreshable)","音乐风格（可刷新）")}" style="flex:1" />
          <button class="btn" id="btnStyleRefresh">${t("Refresh Style","刷新风格")}</button>
        </div>
        ${sections.map((s,i)=>`
          <textarea id="sec_${i}" placeholder="[${s}: ...]\n${t("Write lyrics here","在这里写歌词")}"></textarea>
        `).join("")}
        <textarea id="sec_wiki" placeholder="[WIKI]\n${t("Sources / chapters / references ...","出处章节 / 参考资料 ...")}"></textarea>
        <div class="row">
          <button class="btn" id="btnJingDianFill">${t("Generate JingDian Structure","生成京典结构")}</button>
          <button class="btn" id="btnExportLyrics">${t("Copy / Export","一键复制 / 导出")}</button>
          <button class="btn" id="btnSaveWork">${t("Save to Works","保存到作品中心")}</button>
        </div>
      </div>
    </div>
  `;
}

function subscribePanel(){
  return `
    <div class="panel">
      <div class="panelTitle">${t("Subscribe","订阅")}</div>
      <div style="opacity:.9;line-height:1.55">
        ${t(
          "Free: 10 generations/day. Creator: full features, 3-month trial then $0.99/month.",
          "免费：每天可生成10次。创作者订阅：全功能，3个月试用后 $0.99/月。"
        )}
      </div>
      <div class="row" style="margin-top:10px;">
        <button class="btn" id="btnCheckout">${t("Start Creator Subscription","开通创作者订阅")}</button>
      </div>
    </div>
  `;
}

function settingsPanel(){
  const isAdmin = !!state.me?.isAdmin;
  return `
    <div class="panel">
      <div class="panelTitle">${t("Settings","设置")}</div>
      <div style="opacity:.86">${t("Basic settings (more will be parameterized).","普通设置（后续将全部参数化扩展）。")}</div>
      <div class="grid" style="margin-top:10px;">
        <div class="row">
          <button class="btn" id="btnGlassOn">${t("Glass UI: ON","玻璃效果：开")}</button>
          <button class="btn" id="btnGlassOff">${t("Glass UI: OFF","玻璃效果：关")}</button>
        </div>
        <div class="row">
          <button class="btn" id="btnMicPrompt">${t("Request Microphone","申请麦克风权限")}</button>
        </div>
        ${isAdmin ? `
          <div style="margin-top:10px;opacity:.9">${t("Admin Advanced Settings","管理员高级设置")}</div>
          <div class="row">
            <button class="btn" id="btnAdminPanels">${t("Open Panel Builder","打开面板生成器")}</button>
            <button class="btn" id="btnAdminAnnounce">${t("Post Announcement (3 days)","发布公告（默认3天）")}</button>
          </div>
        ` : ``}
      </div>
    </div>
  `;
}

function adminPanelsPanel(){
  return `
    <div class="panel">
      <div class="panelTitle">${t("Admin: Panel Builder","管理员：面板生成器")}</div>
      <div class="grid">
        <input class="input" id="pKey" placeholder="key (e.g. feed, listen)" />
        <input class="input" id="pTitleEn" placeholder="title en" />
        <input class="input" id="pTitleZh" placeholder="title zh" />
        <div class="row">
          <button class="btn" id="btnCreatePanel">${t("Create Panel","创建面板")}</button>
          <button class="btn" id="btnListPanels">${t("List Panels","列出面板")}</button>
        </div>
        <div id="adminPanelsList"></div>
      </div>
    </div>
  `;
}

function renderPanel(){
  const loggedIn = !!state.me?.loggedIn;
  const p = state.panel;

  if(p==="home") return homePanel();
  if(!loggedIn){
    // allow only a few panels when unauthed
    if(p==="subscribe") return subscribePanel();
    if(p==="feedback") return placeholderPanel(t("Feedback","反馈"), t("Send feedback (coming soon).","提交反馈（即将完善）。"));
    if(p==="settings") return settingsPanel();
    return homePanel();
  }

  if(p==="feed") return placeholderPanel(t("For You","为你推荐"), t("Feed is ready for future expansion (will be real content).","动态已留接口（后续将接入真实内容）。"));
  if(p==="listen") return placeholderPanel(t("Listen / Audio","听 / 音频"),
    t("Audio panel UI is ready. Next: auto-generate background/cover images via OpenAI, voice-reactive disc, progress ring, and 3/6/10/15s capture workflow.",
      "音频面板UI已就绪。下一步：自动生成背景/封面图（OpenAI）、声控胶片盘、进度缺角光圈、3/6/10/15秒截取工作流。"));
  if(p==="watch") return placeholderPanel(t("Watch / Video","看 / 视频"),
    t("Video panel UI is ready. Next: 16:9 or 9:16 player, green progress border, and per-section clip pipeline.",
      "视频面板UI已就绪。下一步：16:9或9:16播放框、绿色进度边框、分节视频生成与拼接管线。"));
  if(p==="creator") return creatorPanel();
  if(p==="works") return worksPanel();
  if(p==="subscribe") return subscribePanel();
  if(p==="feedback") return placeholderPanel(t("Feedback","反馈"), t("Feedback module (DB-backed) will be enabled next.","反馈模块（落库版）下一步启用。"));
  if(p==="settings") return settingsPanel();
  if(p==="admin_panels") return adminPanelsPanel();
  return placeholderPanel("Panel", "Unknown panel");
}

function render(){
  const root = $("#app");
  root.innerHTML = `
    ${topbarHTML()}
    <div class="stage">${renderPanel()}</div>
    ${announcementHTML()}
  `;

  // topbar events
  $("#menuBtn")?.addEventListener("click", ()=>{ state.menuOpen = !state.menuOpen; state.langOpen=false; render(); });
  $("#langBtn")?.addEventListener("click", ()=>{ state.langOpen = !state.langOpen; state.menuOpen=false; render(); });

  // dropdown click
  $("#menuDrop")?.addEventListener("click", (e)=>{
    const item = e.target.closest(".item");
    if(!item) return;
    const p = item.getAttribute("data-panel");
    if(p) setPanel(p);
  });

  $("#langDrop")?.addEventListener("click", async (e)=>{
    const item = e.target.closest(".item");
    if(!item) return;
    const code = item.getAttribute("data-lang");
    if(code){
      state.i18n.lang = code.toLowerCase();
      render();
    }
    if(item.id==="langToggleMore"){
      alert(t("Full language pack generation is on-demand. (Popular 10 shown now)","完整语言包按需生成（当前显示热门10种）。"));
    }
  });

  // user/login
  $("#loginBtn")?.addEventListener("click", ()=>{ state.menuOpen=false; state.langOpen=false; render(); showMenuForSeconds(); });
  $("#userBtn")?.addEventListener("click", ()=>{ /* future: user dropdown */ });

  // home actions
  $("#btnTapMenu")?.addEventListener("click", ()=> showMenuForSeconds());
  $("#btnLoginGoogle")?.addEventListener("click", ()=> location.href="/api/auth/google");
  $("#btnLoginGithub")?.addEventListener("click", ()=> location.href="/api/auth/github");
  $("#btnLoginFacebook")?.addEventListener("click", ()=> location.href="/api/auth/facebook");
  $("#btnLoginWeChat")?.addEventListener("click", ()=> location.href="/api/auth/wechat");
  $("#btnLogout")?.addEventListener("click", async ()=>{
    await api("/api/logout");
    await boot();
  });
  $("#btnMic")?.addEventListener("click", enableMic);

  // settings actions
  $("#btnMicPrompt")?.addEventListener("click", enableMic);
  $("#btnAdminPanels")?.addEventListener("click", ()=> setPanel("admin_panels"));
  $("#btnAdminAnnounce")?.addEventListener("click", async ()=>{
    const content = prompt(t("Announcement content (en):","公告内容（中文也可）:"), "Hello from CSS Studio!");
    if(!content) return;
    await api("/api/admin/announcements", {
      method:"POST",
      headers:{ "content-type":"application/json" },
      body: JSON.stringify({ content_i18n: { en: content, zh: content }, ends_at: Date.now() + 3*24*3600*1000 })
    });
    await loadAnnouncements();
    render();
  });

  // works
  $("#btnRefreshWorks")?.addEventListener("click", loadWorks);

  // creator
  $("#btnJingDianFill")?.addEventListener("click", ()=>{
    const sections = ["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"];
    sections.forEach((s,i)=>{
      const ta = $(`#sec_${i}`);
      if(ta && !ta.value.trim()){
        ta.value = `[${s}: ${t("Title here","此节标题")}]\n`;
      }
    });
    const wiki = $("#sec_wiki");
    if(wiki && !wiki.value.trim()) wiki.value = `[WIKI]\n`;
  });

  $("#btnExportLyrics")?.addEventListener("click", async ()=>{
    const title = $("#cTitle")?.value?.trim() || "Untitled";
    const style = $("#cStyle")?.value?.trim() || "";
    const sections = ["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"];
    let out = `[${title}]\n[Style: ${style}]\n\n`;
    sections.forEach((s,i)=>{
      const v = $(`#sec_${i}`)?.value || "";
      out += (v.trim() ? v.trim() : `[${s}: ]`) + "\n\n";
    });
    const wiki = $("#sec_wiki")?.value || "";
    out += (wiki.trim() ? wiki.trim() : `[WIKI]`) + "\n";
    await navigator.clipboard.writeText(out);
    alert(t("Copied!","已复制！"));
  });

  $("#btnSaveWork")?.addEventListener("click", async ()=>{
    try{
      const title = $("#cTitle")?.value?.trim() || "Untitled";
      const style = $("#cStyle")?.value?.trim() || "";
      const sections = ["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"];
      const secObjs = sections.map((s,i)=>({
        key:s,
        label: ($(`#sec_${i}`)?.value || "").split("\n")[0] || `[${s}: ]`,
        text: ($(`#sec_${i}`)?.value || "").trim()
      }));
      const wiki = ($("#sec_wiki")?.value || "").trim();
      const payload = {
        schemaVersion: 1,
        kind: "song",
        title, style,
        lyric: { template:"jingdian_10", sections: secObjs, wiki },
        media: {},
        meta: { language: state.i18n.lang, tags: [] }
      };
      await api("/api/works", {
        method:"POST",
        headers:{ "content-type":"application/json" },
        body: JSON.stringify({ kind:"song", title, style, payload })
      });
      alert(t("Saved to Works!","已保存到作品中心！"));
      setPanel("works");
      await loadWorks();
    }catch(e){
      alert(String(e));
    }
  });

  // creator style refresh (placeholder)
  $("#btnStyleRefresh")?.addEventListener("click", ()=>{
    const suggestions = [
      "Epic Symphonic Rock / Cinematic Anthem",
      "Ambient Neo-Classical / Healing Zen",
      "Future Pop / Neon Minimal",
      "Electro-Orchestral / Mythic Sci-Fi"
    ];
    $("#cStyle").value = suggestions[Math.floor(Math.random()*suggestions.length)];
  });

  // subscribe checkout
  $("#btnCheckout")?.addEventListener("click", async ()=>{
    try{
      const r = await api("/api/stripe/create-checkout-session", { method:"POST" });
      location.href = r.url;
    }catch(e){
      alert(String(e));
    }
  });

  // admin panels
  $("#btnCreatePanel")?.addEventListener("click", async ()=>{
    try{
      const key = $("#pKey")?.value?.trim() || "custom";
      const en = $("#pTitleEn")?.value?.trim() || key;
      const zh = $("#pTitleZh")?.value?.trim() || en;
      await api("/api/admin/panels", {
        method:"POST",
        headers:{ "content-type":"application/json" },
        body: JSON.stringify({ key, type:"page", title_i18n:{en, zh}, schema:{} })
      });
      await listPanels();
    }catch(e){ alert(String(e)); }
  });
  $("#btnListPanels")?.addEventListener("click", listPanels);

  // Unauthed: tap anywhere on stage to show menu 5s
  if(!state.me?.loggedIn){
    $(".stage")?.addEventListener("click", (e)=>{
      if(e.target.closest(".drop") || e.target.closest(".topbar")) return;
      showMenuForSeconds();
    });
  }
}

async function loadWorks(){
  try{
    const r = await api("/api/works");
    const list = $("#worksList");
    if(!list) return;
    if(!r.works?.length){
      list.innerHTML = `<div style="opacity:.8">${t("No works yet.","还没有作品。")}</div>`;
      return;
    }
    list.innerHTML = r.works.map(w=>{
      const p = w.payload || {};
      const title = escapeHtml(w.title);
      const style = escapeHtml(w.style || "");
      return `
        <div style="border:1px solid rgba(255,255,255,0.12);border-radius:16px;padding:12px;margin-bottom:10px;background:rgba(0,0,0,0.18)">
          <div style="display:flex;justify-content:space-between;gap:10px;align-items:center">
            <div>
              <div style="font-weight:800">${title}</div>
              <div style="opacity:.82;font-size:12px">[Style] ${style}</div>
            </div>
            <div class="row">
              <button class="btn" data-open-listen="${w.id}">${t("Listen","听")}</button>
              <button class="btn" data-open-watch="${w.id}">${t("Watch","看")}</button>
              <button class="btn" data-softdel="${w.id}">${t("Delete","删除")}</button>
            </div>
          </div>
          <details style="margin-top:8px;">
            <summary style="cursor:pointer;opacity:.86">${t("Show lyrics / payload","展开歌词 / 内容")}</summary>
            <pre style="white-space:pre-wrap;opacity:.85;font-size:12px;line-height:1.35">${escapeHtml(JSON.stringify(p, null, 2))}</pre>
          </details>
        </div>
      `;
    }).join("");

    // buttons
    $$("[data-softdel]").forEach(btn=>{
      btn.addEventListener("click", async ()=>{
        const id = btn.getAttribute("data-softdel");
        await api(`/api/works/${id}`, { method:"DELETE" });
        await loadWorks();
      });
    });
    $$("[data-open-listen]").forEach(btn=>{
      btn.addEventListener("click", ()=> setPanel("listen"));
    });
    $$("[data-open-watch]").forEach(btn=>{
      btn.addEventListener("click", ()=> setPanel("watch"));
    });
  }catch(e){
    $("#worksList") && ($("#worksList").innerHTML = `<div style="opacity:.8">${escapeHtml(String(e))}</div>`);
  }
}

async function listPanels(){
  try{
    const r = await api("/api/admin/panels");
    const el = $("#adminPanelsList");
    if(!el) return;
    el.innerHTML = `<pre style="white-space:pre-wrap;opacity:.85">${escapeHtml(JSON.stringify(r.panels, null, 2))}</pre>`;
  }catch(e){
    alert(String(e));
  }
}

async function boot(){
  await loadMe();
  await loadAnnouncements();
  state.panel = parsePanelFromUrl();
  render();
  if(state.me?.loggedIn){
    // after login, we strongly encourage mic permission (user gesture still required)
    // show a subtle prompt by highlighting button
    setTimeout(()=>{ $("#btnMic") && ($("#btnMic").style.outline="2px solid rgba(0,255,58,0.35)"); }, 350);
  }
  if(state.panel==="works" && state.me?.loggedIn) await loadWorks();
}

boot().catch(e=>{
  $("#app").innerHTML = `<div style="padding:20px;color:#fff">Boot error: ${escapeHtml(String(e))}</div>`;
});
