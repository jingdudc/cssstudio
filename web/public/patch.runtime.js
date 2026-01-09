/* CSS Studio runtime patch JS (v1.2.3) */
(function(){
  const LS = {
    lang: "css_lang",
    micGranted: "css_mic_granted_once",
    micDismissed: "css_mic_dismissed",
    lastPanel: "css_last_panel"
  };

  const byId = (id)=>document.getElementById(id);
  const qs = (s, r=document)=>r.querySelector(s);

  function safeJsonParse(s, fallback){
    try{ return JSON.parse(s); }catch(_){ return fallback; }
  }

  async function fetchJSON(url){
    const r = await fetch(url, { credentials:"include" }).catch(()=>null);
    if(!r) return null;
    const t = await r.text().catch(()=>null);
    if(!t) return null;
    try{ return JSON.parse(t); }catch(_){ return null; }
  }

  function ensureModal(){
    if(byId("cssMicModal")) return;
    const el = document.createElement("div");
    el.id = "cssMicModal";
    el.innerHTML = `
      <div class="card">
        <div class="row">
          <div id="cssMicIcon" aria-hidden="true"></div>
          <div style="flex:1; min-width:0">
            <p class="title" id="cssMicTitle">Enable Microphone</p>
            <p class="desc" id="cssMicDesc">Mic is needed to speak the wake word.</p>
          </div>
        </div>
        <div class="actions">
          <button id="cssMicLater">Later</button>
          <button id="cssMicEnable" class="primary">Enable</button>
        </div>
      </div>
    `;
    document.body.appendChild(el);

    byId("cssMicLater").addEventListener("click", ()=>{
      localStorage.setItem(LS.micDismissed, "1");
      el.classList.remove("show");
    });

    byId("cssMicEnable").addEventListener("click", async ()=>{
      const ok = await requestMic();
      if(ok){
        localStorage.setItem(LS.micGranted, "1");
        el.classList.remove("show");
        // If not logged-in, open login menu to guide user.
        openLoginMenu();
      }
    });
  }

  function setModalStrings(bundle){
    const t = byId("cssMicTitle");
    const d = byId("cssMicDesc");
    if(t) t.textContent = bundle.enableMic || "Enable Microphone";
    if(d) d.textContent = bundle.micTip || "Mic is needed to speak the wake word.";
    const b = byId("cssMicEnable");
    if(b) b.textContent = bundle.enableMic || "Enable";
    const later = byId("cssMicLater");
    if(later) later.textContent = (bundle.later || "Later");
  }

  async function requestMic(){
    try{
      const stream = await navigator.mediaDevices.getUserMedia({ audio:true });
      // stop immediately; we only need permission
      stream.getTracks().forEach(t=>t.stop());
      return true;
    }catch(e){
      console.warn("[cssstudio] mic denied:", e);
      return false;
    }
  }

  async function micPermissionState(){
    try{
      if(!navigator.permissions) return "unknown";
      const st = await navigator.permissions.query({ name:"microphone" });
      return st.state || "unknown";
    }catch(_){
      return "unknown";
    }
  }

  function showMicModalOnce(strings){
    ensureModal();
    setModalStrings(strings);
    const modal = byId("cssMicModal");
    const already = localStorage.getItem(LS.micGranted) === "1";
    const dismissed = localStorage.getItem(LS.micDismissed) === "1";
    if(already || dismissed) return;
    modal.classList.add("show");
  }

  function currentLang(){
    return localStorage.getItem(LS.lang) || "en";
  }

  function applySlogan(strings){
    // Try to find slogan node (your homepage line)
    const slogan = qs(".slogan") || qs(".tagline") || Array.from(document.querySelectorAll("div, p, span")).find(x => (x.textContent||"").includes('Say "CSS"'));
    if(slogan && strings.slogan) slogan.textContent = strings.slogan;
  }

  function ensureLangLoginHandlers(panels, stringsAll){
    const langBtn = byId("langBtn");
    const langMenu = byId("langMenu");
    const userBtn = byId("userBtn");
    const userMenu = byId("userMenu");

    if(!langBtn || !langMenu || !userBtn || !userMenu) return;

    // Build language list (default 10 + More/Less)
    const ALL_LANGS = [
      "en","zh","es","fr","de","ja","ko","it","pt","ru",
      "ar","hi","tr","vi","th","id","ms","nl","sv","da",
      "no","fi","pl","cs","uk","he","fa","ur","bn","ta",
      "te","mr","gu","pa","ml","kn","si","my","km","lo",
      "el","ro","hu","bg","sr","hr","sk","sl","lt","lv",
      "et","sw","zu","af","fil"
    ];

    let expanded = false;

    function langLabel(code){
      try{
        const dn = new Intl.DisplayNames([currentLang()], { type:"language" });
        return dn.of(code) || code.toUpperCase();
      }catch(_){
        return code.toUpperCase();
      }
    }

    function renderLangMenu(){
      const top10 = ALL_LANGS.slice(0,10);
      const list = expanded ? ALL_LANGS : top10;
      const more = (stringsAll[currentLang()]?.more) || "More";
      const less = (stringsAll[currentLang()]?.less) || "Less";
      const toggleText = expanded ? less : more;

      langMenu.innerHTML = `
        <div class="menuCard" style="min-width: 220px; padding:10px;">
          <div style="display:flex; flex-direction:column; gap:6px;">
            ${list.map(code => `
              <button class="pill" data-lang="${code}" style="text-align:left; width:100%; justify-content:flex-start;">
                ${langLabel(code)}
              </button>
            `).join("")}
            <div style="height:6px;"></div>
            <button class="pill" id="cssLangToggle" style="opacity:0.9; width:100%; justify-content:center;">
              ${toggleText}
            </button>
          </div>
        </div>
      `;

      const toggle = byId("cssLangToggle");
      if(toggle){
        toggle.addEventListener("click", (e)=>{
          e.stopPropagation();
          expanded = !expanded;
          renderLangMenu();
        });
      }

      langMenu.querySelectorAll("button[data-lang]").forEach(btn=>{
        btn.addEventListener("click", (e)=>{
          e.stopPropagation();
          const code = btn.getAttribute("data-lang") || "en";
          localStorage.setItem(LS.lang, code);
          langBtn.textContent = (code || "EN").toUpperCase();
          hideMenu(langMenu);
          // Apply local strings (EN/ZH guaranteed); others keep EN but language label changes.
          const bundle = stringsAll[code] || stringsAll.en || {};
          applySlogan(bundle);
          // mic modal strings update
          setModalStrings(bundle);
        });
      });
    }

    // Panels for login dropdown (always available)
    function renderUserMenu(){
      const isAuthed = !!(document.cookie||"").match(/cssstudio|session|auth/i); // best-effort
      const s = stringsAll[currentLang()] || stringsAll.en || {};
      const loginText = s.login || "Login";

      const providers = [
        { id:"google", title:"Google",  href:"/api/auth/google" },
        { id:"github", title:"GitHub",  href:"/api/auth/github" },
        { id:"facebook", title:"Facebook", href:"/api/auth/facebook" },
        { id:"twitter", title:"X / Twitter", href:"/api/auth/twitter" }
      ];

      userMenu.innerHTML = `
        <div class="menuCard" style="min-width: 260px; padding:10px;">
          <div style="display:flex; flex-direction:column; gap:8px;">
            <div style="color:rgba(255,255,255,0.70); font-size:12px; padding:2px 6px;">
              ${isAuthed ? "Panels" : loginText}
            </div>

            ${isAuthed ? "" : `
              <div style="display:flex; flex-direction:column; gap:6px;">
                ${providers.map(p=>`
                  <a class="pill" href="${p.href}" style="text-decoration:none; display:flex; justify-content:space-between; align-items:center;">
                    <span>${p.title}</span><span style="opacity:0.7">→</span>
                  </a>
                `).join("")}
              </div>
              <div style="height:8px"></div>
            `}

            <div style="display:flex; flex-direction:column; gap:6px;">
              ${panels.filter(x=>x.id!=="home").map(p=>`
                <button class="pill" data-panel="${p.path}" style="text-align:left; width:100%; justify-content:flex-start;">
                  ${p.title}
                </button>
              `).join("")}
            </div>
          </div>
        </div>
      `;

      // Selecting a panel hides menu immediately, then navigates
      userMenu.querySelectorAll("button[data-panel]").forEach(btn=>{
        btn.addEventListener("click", (e)=>{
          e.stopPropagation();
          const path = btn.getAttribute("data-panel");
          if(path){
            localStorage.setItem(LS.lastPanel, path);
            hideMenu(userMenu);
            window.location.href = path;
          }
        });
      });
    }

    function showMenu(menu){
      menu.classList.remove("hidden");
      menu.style.display = "block";
    }
    function hideMenu(menu){
      menu.classList.add("hidden");
      menu.style.display = "none";
    }

    // expose for mic flow
    window.__cssstudio_openLoginMenu = function(){
      renderUserMenu();
      showMenu(userMenu);
    };

    // initial labels
    langBtn.textContent = currentLang().toUpperCase();

    renderLangMenu();
    renderUserMenu();

    langBtn.addEventListener("click", (e)=>{
      e.stopPropagation();
      const open = !langMenu.classList.contains("hidden");
      if(open){ hideMenu(langMenu); return; }
      renderLangMenu();
      showMenu(langMenu);
      hideMenu(userMenu);
    });

    userBtn.addEventListener("click", (e)=>{
      e.stopPropagation();
      const open = !userMenu.classList.contains("hidden");
      if(open){ hideMenu(userMenu); return; }
      renderUserMenu();
      showMenu(userMenu);
      hideMenu(langMenu);
    });

    // close menus on outside click
    document.addEventListener("click", ()=>{
      hideMenu(langMenu);
      hideMenu(userMenu);
    });

    // fix: dropdown never covers panels → menus are floating, but we also auto-hide on scroll/touch
    window.addEventListener("scroll", ()=>{
      hideMenu(langMenu);
      hideMenu(userMenu);
    }, { passive:true });

    // Fix button label after login: best-effort show email/avatar if present in DOM somewhere
    const possible = qs("[data-user-email]") || qs(".userEmail") || qs(".profileEmail");
    if(possible && (possible.textContent||"").includes("@")){
      userBtn.textContent = (possible.textContent||"").trim();
    }
  }

  function openLoginMenu(){
    if(typeof window.__cssstudio_openLoginMenu === "function"){
      window.__cssstudio_openLoginMenu();
    }
  }

  // Audio-reactive aura (more sensitive after mic permission)
  function attachAudioReactive(){
    const logo = byId("logo");
    if(!logo) return;

    async function startAnalyser(){
      try{
        const stream = await navigator.mediaDevices.getUserMedia({ audio:true });
        const ctx = new (window.AudioContext || window.webkitAudioContext)();
        const src = ctx.createMediaStreamSource(stream);
        const analyser = ctx.createAnalyser();
        analyser.fftSize = 2048;
        src.connect(analyser);

        const data = new Uint8Array(analyser.frequencyBinCount);

        function tick(){
          analyser.getByteFrequencyData(data);
          let sum = 0;
          for(let i=0;i<data.length;i++) sum += data[i];
          const avg = sum / data.length; // 0..255

          // make it VERY sensitive as requested:
          // gentle voice should still trigger big change.
          const v = Math.min(1, Math.max(0, (avg - 6) / 35)); // aggressive normalization
          if(v > 0.10){
            logo.classList.add("listening");
            if(v > 0.35) logo.classList.add("strong"); else logo.classList.remove("strong");
            // boost glow via inline filter
            const boost = 1 + v * 2.2;
            logo.style.transform = `translateZ(0) scale(${1 + v*0.02})`;
            logo.style.boxShadow = `
              0 0 0 1px rgba(255,255,255,0.10) inset,
              0 0 0 2px rgba(0,255,102,${0.12 + v*0.20}) inset,
              0 18px 60px rgba(0,0,0,0.55),
              0 0 ${80 + v*220}px rgba(0,255,102,${0.22 + v*0.50})
            `;
            logo.style.filter = `drop-shadow(0 0 ${18 + v*28}px rgba(0,255,102,${0.22 + v*0.6}))`;
          }else{
            logo.classList.remove("listening","strong");
            logo.style.transform = "translateZ(0)";
            logo.style.boxShadow = "";
            logo.style.filter = "";
          }
          requestAnimationFrame(tick);
        }
        tick();
      }catch(e){
        console.warn("[cssstudio] analyser not available:", e);
      }
    }

    // start only if already granted once (so we don't spam prompts)
    if(localStorage.getItem(LS.micGranted)==="1"){
      startAnalyser();
    }
  }

  async function init(){
    // Pull server-provided panels + strings (EN/ZH)
    const uiPanels = await fetchJSON("/api/ui/panels");
    const uiStrings = await fetchJSON("/api/ui/strings");
    const panels = uiPanels?.panels || [];
    const stringsAll = uiStrings?.strings || { en:{}, zh:{} };

    // Apply EN default slogan immediately (then override by chosen language)
    const lang = currentLang();
    const bundle = stringsAll[lang] || stringsAll.en || {};
    applySlogan(bundle);

    // ensure menus pinned & correct behavior
    ensureLangLoginHandlers(panels, stringsAll);

    // mic prompt:
    // - show once on homepage (or any panel) if not granted/dismissed
    // - if permission already granted, do not show again
    const perm = await micPermissionState();
    if(perm === "granted"){
      localStorage.setItem(LS.micGranted, "1");
    }else{
      showMicModalOnce(bundle);
    }

    // audio-reactive logo (only after permission granted once)
    attachAudioReactive();

    // FIX: logo sub text overlap on some layouts → enforce centering stack
    const logo = byId("logo");
    if(logo){
      logo.style.display = "grid";
      logo.style.alignContent = "center";
      logo.style.justifyItems = "center";
    }
  }

  // Run after DOM ready
  if(document.readyState === "loading"){
    document.addEventListener("DOMContentLoaded", init);
  }else{
    init();
  }
})();
