const $ = (s)=>document.querySelector(s);
const el = (tag, cls)=>{ const d=document.createElement(tag); if(cls) d.className=cls; return d; };

let ME = { loggedIn:false, user:null, settings:null };
let UI = { lang:"en", menuOpen:false, panelOpen:false, panelKey:"", micEnabled:false, audioLevel:0, micBufSec:20, wakeWord:"CSS", hideTimer:null };

const LANGS = [
  ["en","English"],["zh","中文"],["es","Español"],["fr","Français"],["de","Deutsch"],["ja","日本語"],["ko","한국어"],["pt","Português"],["ru","Русский"],["ar","العربية"],
  ["hi","हिन्दी"],["it","Italiano"],["tr","Türkçe"],["vi","Tiếng Việt"],["th","ไทย"],["id","Bahasa Indonesia"],["nl","Nederlands"],["sv","Svenska"],["pl","Polski"],["uk","Українська"],
  ["he","עברית"],["fa","فارسی"],["ur","اردو"],["bn","বাংলা"],["ta","தமிழ்"],["te","తెలుగు"],["sw","Kiswahili"],["el","Ελληνικά"],["ro","Română"],["hu","Magyar"]
];

const T = {
  en:{ login:"Login", logout:"Logout", language:"Language",
    foryou:"For You", feed:"Feed", listen:"Listen", watch:"Watch", works:"Works", studio:"Studio",
    lyric:"Lyric Builder", settings:"Settings", integrations:"Integrations", templates:"Templates",
    suno:"Suno (Soon)", subscribe:"Subscribe", feedback:"Feedback",
    mic:"Enable Mic", micOn:"Mic Enabled", wakeHint:"Say “CSS” to capture last seconds",
    capture:"Capture", seconds:"seconds", genSong:"Generate Song", genOpera:"Generate Opera (3–5 scenes)",
    copy:"Copy", export:"Export", addWork:"Save to Works", close:"Close", more:"More languages", search:"Search language...",
    cover:"Cover image", audio:"Audio file", video:"Video file",
    play:"Play", pause:"Pause", stop:"Stop"
  },
  zh:{ login:"登录", logout:"退出", language:"语言",
    foryou:"为你推荐", feed:"动态", listen:"听/音频", watch:"看/视频", works:"作品中心", studio:"创作台",
    lyric:"歌词工坊", settings:"设置", integrations:"接口扩展", templates:"模板库",
    suno:"Suno（即将接入）", subscribe:"订阅", feedback:"反馈",
    mic:"启用麦克风", micOn:"麦克风已启用", wakeHint:"说出“CSS”截取最近几秒",
    capture:"截取", seconds:"秒", genSong:"生成单曲", genOpera:"生成歌剧(3–5场)",
    copy:"复制", export:"导出", addWork:"保存到作品", close:"关闭", more:"更多语言", search:"搜索语言...",
    cover:"封面图片", audio:"音频文件", video:"视频文件",
    play:"播放", pause:"暂停", stop:"停止"
  }
};
function tr(key){ const lang = UI.lang in T ? UI.lang : "en"; return (T[lang]&&T[lang][key]) || (T.en[key]||key); }

async function apiGet(url){ const r=await fetch(url,{credentials:"include"}); return await r.json().catch(()=>null); }
async function apiPost(url, body){
  const r=await fetch(url,{method:"POST",headers:{"Content-Type":"application/json"},credentials:"include",body:JSON.stringify(body||{})});
  return await r.json().catch(()=>null);
}

function setTopbarMode(){
  const topbar = $("#topbar");
  if (ME.loggedIn){ topbar.classList.remove("hidden"); return; }
  topbar.classList.add("hidden");
}
function showTopbarFor5s(){
  if (ME.loggedIn) return;
  const topbar = $("#topbar");
  topbar.classList.remove("hidden");
  clearTimeout(UI.hideTimer);
  UI.hideTimer = setTimeout(()=> topbar.classList.add("hidden"), 5000);
}

function renderMenu(){
  const menu = $("#menu");
  menu.innerHTML = "";
  const addItem = (label, sub, onClick)=>{
    const it=el("div","menuItem");
    const left=el("div","menuLeft");
    const title=el("div"); title.textContent=label;
    const badge=el("div","badge"); badge.textContent=sub||"";
    left.appendChild(title); left.appendChild(badge);
    it.appendChild(left);
    it.addEventListener("click", ()=>{ onClick && onClick(); });
    menu.appendChild(it);
  };
  const sep=()=>{ const s=el("div","sep"); menu.appendChild(s); };

  if (!ME.loggedIn){
    addItem("Google","OAuth", ()=> location.href="/api/auth/google");
    addItem("GitHub","OAuth", ()=> location.href="/api/auth/github");
    addItem("Facebook","OAuth", ()=> location.href="/api/auth/facebook");
    addItem("WeChat","QR/OAuth", ()=> location.href="/api/auth/wechat");
    sep();
    addItem(tr("login"), "", ()=> location.href="/api/auth/google");
    return;
  }

  // Logged in: show ALL panels (always)
  addItem(tr("foryou"), "Home", ()=> openPanel("foryou"));
  addItem(tr("feed"), "Timeline", ()=> openPanel("feed"));
  addItem(tr("listen"), "Audio", ()=> openPanel("listen"));
  addItem(tr("watch"), "Video", ()=> openPanel("watch"));
  sep();
  addItem(tr("studio"), "Create", ()=> openPanel("studio"));
  addItem(tr("lyric"), "京典十节 + 更多", ()=> openPanel("lyric"));
  addItem(tr("templates"), "Lyric/Scene presets", ()=> openPanel("templates"));
  addItem(tr("suno"), "Future API", ()=> openPanel("suno"));
  sep();
  addItem(tr("works"), "Library", ()=> openPanel("works"));
  addItem(tr("settings"), "Basic + Advanced", ()=> openPanel("settings"));
  addItem(tr("integrations"), "Providers & hooks", ()=> openPanel("integrations"));
  addItem(tr("subscribe"), "Get updates", ()=> openPanel("subscribe"));
  addItem(tr("feedback"), "Tell us anything", ()=> openPanel("feedback"));
  sep();
  addItem(tr("logout"), "Clear session", async ()=>{ await apiGet("/api/logout"); await boot(); });
}

function openMenu(){ UI.menuOpen=true; $("#menu").classList.remove("hidden"); renderMenu(); }
function closeMenu(){ UI.menuOpen=false; $("#menu").classList.add("hidden"); }

function openPanel(key){
  if (!ME.loggedIn) return;
  UI.panelOpen=true; UI.panelKey=key;
  const host=$("#panelHost");
  host.classList.remove("hidden");
  host.innerHTML="";
  if (key==="foryou") return renderForYou(host);
  if (key==="feed") return renderFeed(host);
  if (key==="listen") return renderListen(host);
  if (key==="watch") return renderWatch(host);
  if (key==="studio") return renderStudio(host);
  if (key==="lyric") return renderLyric(host);
  if (key==="templates") return renderTemplates(host);
  if (key==="suno") return renderSuno(host);
  if (key==="works") return renderWorks(host);
  if (key==="settings") return renderSettings(host);
  if (key==="integrations") return renderIntegrations(host);
  if (key==="subscribe") return renderSubscribe(host);
  if (key==="feedback") return renderFeedback(host);
}
function closePanel(){ UI.panelOpen=false; $("#panelHost").classList.add("hidden"); $("#panelHost").innerHTML=""; }

/* -------------------- Modal -------------------- */
function modal(title, bodyEl){
  $("#modalTitle").textContent=title;
  const b=$("#modalBody"); b.innerHTML=""; b.appendChild(bodyEl);
  $("#modal").classList.remove("hidden");
}
function closeModal(){ $("#modal").classList.add("hidden"); }

function renderLanguagePicker(){
  const wrap=el("div");
  const search=el("input"); search.placeholder=tr("search"); wrap.appendChild(search);
  const grid=el("div","langGrid"); wrap.appendChild(grid);
  const top10=LANGS.slice(0,10);
  const all=LANGS.slice();
  const makeBtn=(code,name)=>{
    const b=el("button","langBtn");
    b.textContent=`${name}  ·  ${code.toUpperCase()}`;
    b.addEventListener("click", ()=>{
      UI.lang=code; localStorage.setItem("css_lang", code);
      $("#langBtn").textContent=code.toUpperCase();
      renderMenu(); if (UI.panelOpen) openPanel(UI.panelKey);
      closeModal();
    });
    return b;
  };
  function allFiltered(q){
    const s=(q||"").trim().toLowerCase();
    if (!s) return all;
    return all.filter(([c,n])=> c.toLowerCase().includes(s) || n.toLowerCase().includes(s));
  }
  function renderList(list){
    grid.innerHTML="";
    list.forEach(([c,n])=> grid.appendChild(makeBtn(c,n)));
    const more=el("button","langBtn"); more.textContent=tr("more");
    more.addEventListener("click", ()=> renderList(allFiltered(search.value)));
    grid.appendChild(more);
  }
  search.addEventListener("input", ()=> renderList(allFiltered(search.value)));
  renderList(top10);
  modal(tr("language"), wrap);
}

/* -------------------- Helpers -------------------- */
function clamp(v,min,max){ return Math.max(min, Math.min(max,v)); }
function uid(){ return Math.random().toString(16).slice(2) + Date.now().toString(16); }

function panelHeader(host, title, sub){
  const t=el("div","panelTitle"); t.textContent=title;
  const s=el("div","panelSub"); s.textContent=sub||"";
  host.appendChild(t); host.appendChild(s);
}

/* -------------------- Mic (wake word) + Logo audio-reactive -------------------- */
let micAudioCtx=null, micAnalyser=null, micStream=null, micRecorder=null, speechRec=null;
let micChunks=[];
function trimMicChunks(){
  const maxSec = (ME.settings && ME.settings.advanced && ME.settings.advanced.micBufferSeconds) || UI.micBufSec;
  const cutoff = Date.now() - maxSec*1000;
  micChunks = micChunks.filter(x=>x.ts >= cutoff);
}
async function enableMic(){
  if (UI.micEnabled) return;
  micStream = await navigator.mediaDevices.getUserMedia({ audio:true });
  UI.micEnabled=true;

  micAudioCtx = new (window.AudioContext||window.webkitAudioContext)();
  const src=micAudioCtx.createMediaStreamSource(micStream);
  micAnalyser=micAudioCtx.createAnalyser(); micAnalyser.fftSize=2048;
  src.connect(micAnalyser);
  tickMicAudio();

  const mime = MediaRecorder.isTypeSupported("audio/webm") ? "audio/webm" : "";
  micRecorder = new MediaRecorder(micStream, mime?{mimeType:mime}:undefined);
  micRecorder.ondataavailable=(e)=>{
    if (e.data && e.data.size){
      micChunks.push({ts:Date.now(), blob:e.data});
      trimMicChunks();
    }
  };
  micRecorder.start(1000);

  const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
  if (SR){
    speechRec = new SR();
    speechRec.continuous=true;
    speechRec.interimResults=true;
    speechRec.lang = UI.lang==="zh" ? "zh-CN" : "en-US";
    speechRec.onresult=(ev)=>{
      let text="";
      for (let i=ev.resultIndex;i<ev.results.length;i++){
        const r=ev.results[i];
        if (r && r[0] && r[0].transcript) text += " " + r[0].transcript;
      }
      if (text.toLowerCase().includes(UI.wakeWord.toLowerCase())) autoGenerateFromVoice(6);
    };
    speechRec.onerror=()=>{};
    speechRec.onend=()=>{ if (UI.micEnabled) try{ speechRec.start(); }catch{} };
    try{ speechRec.start(); }catch{}
  }
}
function tickMicAudio(){
  if (!micAnalyser) return;
  const arr=new Uint8Array(micAnalyser.frequencyBinCount);
  micAnalyser.getByteFrequencyData(arr);
  let sum=0; for (let i=0;i<arr.length;i++) sum+=arr[i];
  UI.audioLevel = sum/arr.length/255;
  applyAudioToLogo(UI.audioLevel);
  requestAnimationFrame(tickMicAudio);
}
function applyAudioToLogo(level){
  const disc=$("#disc");
  if (!ME.loggedIn) return;
  const enable = UI.micEnabled && ME.settings && ME.settings.visuals && ME.settings.visuals.enableAudioReactive;
  if (!enable){ disc.classList.remove("audio"); return; }
  disc.classList.add("audio");
  const inner=disc.querySelector(".discInner");
  const s=1+clamp(level*0.10,0,0.12);
  inner.style.transform=`scale(${s.toFixed(3)})`;
  const aura=Number(ME.settings.visuals.aura||18);
  const add=Math.round(level*26);
  inner.style.boxShadow =
    `inset 0 0 0 1px rgba(255,255,255,.06),
     0 0 0 ${(aura+add)}px rgba(0,255,58,.11),
     0 0 0 ${(aura+add+18)}px rgba(0,255,58,.07)`;
}
async function captureLastSeconds(sec){
  trimMicChunks();
  if (sec<=0) return null;
  const cutoff = Date.now() - sec*1000;
  const parts = micChunks.filter(x=>x.ts >= cutoff).map(x=>x.blob);
  if (!parts.length) return null;
  return new Blob(parts, { type: parts[0].type || "audio/webm" });
}

/* -------------------- Media Analyzer (Listen/Watch) -------------------- */
function createMediaAnalyzer(mediaEl){
  const st = { ctx:null, analyser:null, src:null, raf:0, level:0 };
  function start(){
    if (st.ctx) return;
    st.ctx = new (window.AudioContext||window.webkitAudioContext)();
    st.analyser = st.ctx.createAnalyser(); st.analyser.fftSize = 2048;
    st.src = st.ctx.createMediaElementSource(mediaEl);
    st.src.connect(st.analyser);
    st.analyser.connect(st.ctx.destination);
  }
  function stop(){
    if (st.raf) cancelAnimationFrame(st.raf);
    st.raf=0;
    st.level=0;
  }
  function tick(onLevel){
    if (!st.analyser) return;
    const arr=new Uint8Array(st.analyser.frequencyBinCount);
    st.analyser.getByteFrequencyData(arr);
    let sum=0; for (let i=0;i<arr.length;i++) sum+=arr[i];
    st.level = sum/arr.length/255;
    onLevel(st.level);
    st.raf = requestAnimationFrame(()=>tick(onLevel));
  }
  return { start, stop, tick };
}

function setRingProgress(svgRoot, progress01){
  const ring = svgRoot.querySelector("circle.ring");
  const r = Number(ring.getAttribute("r"));
  const c = 2*Math.PI*r;
  ring.style.strokeDasharray = `${c.toFixed(2)} ${c.toFixed(2)}`;
  // "缺角"：进度越大，显示越少
  const dash = c * (1 - clamp(progress01,0,1));
  ring.style.strokeDashoffset = `${dash.toFixed(2)}`;
}

function setReelReactive(reelEl, level){
  const aura = Number(ME.settings.visuals.aura||18);
  const add = Math.round(level*26);
  const s = 1 + clamp(level*0.10,0,0.12);
  reelEl.style.transform = `scale(${s.toFixed(3)})`;
  reelEl.style.boxShadow =
    `inset 0 0 0 1px rgba(255,255,255,.06),
     0 0 0 ${(aura+add)}px rgba(0,255,58,.10),
     0 0 0 ${(aura+add+18)}px rgba(0,255,58,.06)`;
}

/* -------------------- Builders -------------------- */
function buildJingDian10(title, style){
  const parts=["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"];
  const lines=[];
  lines.push(`# ${title||"Untitled"}`);
  lines.push(`Style: ${style||"京典 / Sacred Pop / Cinematic"}`);
  lines.push("");
  parts.forEach((p,i)=>{ lines.push(`## ${i+1}. ${p}`); lines.push(`[English narration x4 + incantation x1]`); lines.push(""); });
  return lines.join("\n");
}
function buildMiniOpera(title){
  const n=3+Math.floor(Math.random()*3);
  const lines=[`# ${title||"Untitled Opera"}`,`Type: Mini Opera (${n} scenes)`,""];
  for (let i=1;i<=n;i++){
    lines.push(`## Scene ${i}`);
    lines.push(`- Setting: [auto]`);
    lines.push(`- Motif: [auto]`);
    lines.push(`- Hook: [auto]`);
    lines.push("");
  }
  return lines.join("\n");
}

async function autoGenerateFromVoice(sec){
  const blob = UI.micEnabled ? await captureLastSeconds(sec) : null;
  const baseTitle = sec>0 ? (blob ? `Voice Capture ${sec}s` : `CSS Invocation ${sec}s`) : `CSS Click`;
  const song = buildJingDian10(baseTitle, "京典 / Sacred Pop / Cinematic");
  const opera = buildMiniOpera(baseTitle);
  if (ME.loggedIn){
    await apiPost("/api/works/add", { type:"voice", title: baseTitle, payload:{ seconds:sec, hasAudio:!!blob, song, opera } });
  }
  openPanel("works");
}

/* -------------------- Panels -------------------- */
function renderForYou(host){
  panelHeader(host, tr("foryou"), "Personalized prompts & inspiration (placeholder)");
  const box=el("div","field");
  box.innerHTML = `<div class="mini">Future: curated prompts, trending styles, your motifs.</div>`;
  host.appendChild(box);
}
function renderFeed(host){
  panelHeader(host, tr("feed"), "Activity feed (placeholder)");
  const box=el("div","field");
  box.innerHTML = `<div class="mini">Future: community feed, your updates, subscriptions.</div>`;
  host.appendChild(box);
}

function buildMediaStage({kind}){
  const stage=el("div","mediaStage");
  const bg=el("div","bg");
  bg.style.backgroundImage = `radial-gradient(600px 300px at 50% 65%, rgba(0,255,58,.14), rgba(0,0,0,.75))`;
  const center=el("div","center");
  const wrap=el("div","reelWrap");
  const reel=el("div","reel");
  const label=el("div","reelLabel"); label.innerHTML = `<span>${kind==="video" ? "🎞" : "💿"}</span>`;
  const svgNS="http://www.w3.org/2000/svg";
  const svg=document.createElementNS(svgNS,"svg");
  svg.setAttribute("class","ringSvg");
  svg.setAttribute("viewBox","0 0 120 120");
  const track=document.createElementNS(svgNS,"circle");
  track.setAttribute("class","track");
  track.setAttribute("cx","60"); track.setAttribute("cy","60"); track.setAttribute("r","48");
  const ring=document.createElementNS(svgNS,"circle");
  ring.setAttribute("class","ring");
  ring.setAttribute("cx","60"); ring.setAttribute("cy","60"); ring.setAttribute("r","48");
  ring.style.transformOrigin="60px 60px";
  ring.style.transform="rotate(-90deg)";
  svg.appendChild(track); svg.appendChild(ring);

  wrap.appendChild(reel);
  wrap.appendChild(svg);
  wrap.appendChild(label);
  center.appendChild(wrap);
  bg.appendChild(center);
  stage.appendChild(bg);

  const controls=el("div","controls");

  const row1=el("div","row");
  const cover=el("input"); cover.type="file"; cover.accept="image/*";
  const media=el("input"); media.type="file"; media.accept = kind==="video" ? "video/*" : "audio/*";
  row1.appendChild(cover); row1.appendChild(media);
  controls.appendChild(row1);

  const player = kind==="video" ? el("video") : el("audio");
  player.controls=true;
  player.style.width="100%";
  player.style.marginTop="6px";
  controls.appendChild(player);

  const btnRow=el("div","row");
  const play=el("button","btn"); play.textContent=tr("play");
  const pause=el("button","btn"); pause.textContent=tr("pause");
  const stop=el("button","btn"); stop.textContent=tr("stop");
  btnRow.appendChild(play); btnRow.appendChild(pause); btnRow.appendChild(stop);
  controls.appendChild(btnRow);

  stage.appendChild(controls);

  return { stage, bg, reel, svg, ring, cover, media, player, play, pause, stop };
}

function wireMediaStage(stageObj){
  const { bg, reel, svg, cover, media, player, play, pause, stop } = stageObj;

  let coverUrl="";
  let mediaUrl="";
  let analyzer=null;
  let animOn=false;

  function setBg(url){
    if (!url) return;
    bg.style.backgroundImage = `url("${url}")`;
  }

  cover.addEventListener("change", ()=>{
    const f=cover.files && cover.files[0];
    if (!f) return;
    if (coverUrl) URL.revokeObjectURL(coverUrl);
    coverUrl = URL.createObjectURL(f);
    setBg(coverUrl);
  });

  media.addEventListener("change", ()=>{
    const f=media.files && media.files[0];
    if (!f) return;
    if (mediaUrl) URL.revokeObjectURL(mediaUrl);
    mediaUrl = URL.createObjectURL(f);
    player.src = mediaUrl;
    player.load();
    if (!coverUrl){ setBg(mediaUrl); } // fallback: if user didn't pick cover, still try
  });

  play.addEventListener("click", async ()=>{
    try{
      await player.play();
      reel.classList.add("rotating");
      if (!analyzer){
        analyzer = createMediaAnalyzer(player);
        analyzer.start();
      }
      if (!animOn){
        animOn=true;
        analyzer.tick((lvl)=> setReelReactive(reel, lvl));
      }
    }catch{}
  });
  pause.addEventListener("click", ()=>{
    player.pause();
    reel.classList.remove("rotating");
  });
  stop.addEventListener("click", ()=>{
    player.pause(); player.currentTime = 0;
    reel.classList.remove("rotating");
  });

  function updateProgress(){
    const d = player.duration;
    const t = player.currentTime;
    const p = (d && isFinite(d) && d>0) ? (t/d) : 0;
    setRingProgress(svg, p);
    requestAnimationFrame(updateProgress);
  }
  updateProgress();

  player.addEventListener("ended", ()=>{
    reel.classList.remove("rotating");
    setRingProgress(svg, 1); // 完全缺角
  });

  // init ring as 0 progress (no缺角)
  setRingProgress(svg, 0);
}

function renderListen(host){
  panelHeader(host, tr("listen"), "Audio reactive 💿 · cover=background · progress ring becomes missing wedge");
  const f=el("div","field");
  const micBtn=el("button","btn"); micBtn.textContent = UI.micEnabled ? tr("micOn") : tr("mic");
  micBtn.addEventListener("click", async ()=>{
    try{ await enableMic(); micBtn.textContent = UI.micEnabled ? tr("micOn") : tr("mic"); }catch{ alert("Mic permission denied."); }
  });
  const hint=el("div","mini"); hint.style.marginTop="8px"; hint.textContent = tr("wakeHint");
  f.appendChild(micBtn); f.appendChild(hint);
  host.appendChild(f);

  const stageObj = buildMediaStage({kind:"audio"});
  host.appendChild(stageObj.stage);
  wireMediaStage(stageObj);

  const capRow=el("div","row field");
  [3,6,10,15].forEach(sec=>{
    const b=el("button","btn"); b.textContent=`${tr("capture")} ${sec}${tr("seconds")}`;
    b.addEventListener("click", ()=> autoGenerateFromVoice(sec));
    capRow.appendChild(b);
  });
  host.appendChild(capRow);
}

function renderWatch(host){
  panelHeader(host, tr("watch"), "Video reactive 🎞 · same stage as Listen");
  const stageObj = buildMediaStage({kind:"video"});
  host.appendChild(stageObj.stage);
  wireMediaStage(stageObj);
}

function renderStudio(host){
  panelHeader(host, tr("studio"), "One-click creation: song / opera");
  const row=el("div","row field");
  const song=el("button","btn"); song.textContent=tr("genSong");
  song.addEventListener("click", ()=> autoGenerateFromVoice(0));
  const opera=el("button","btn"); opera.textContent=tr("genOpera");
  opera.addEventListener("click", async ()=>{
    const title=`CSS Studio Opera ${new Date().toLocaleString()}`;
    const text=buildMiniOpera(title);
    await apiPost("/api/works/add", { type:"opera", title, payload:{ text } });
    openPanel("works");
  });
  row.appendChild(song); row.appendChild(opera);
  host.appendChild(row);
}

function renderLyric(host){
  panelHeader(host, tr("lyric"), "Template → Auto 10 parts → Copy/Export → Future: Suno API");
  const micRow=el("div","field");
  const micBtn=el("button","btn"); micBtn.textContent = UI.micEnabled ? tr("micOn") : tr("mic");
  micBtn.addEventListener("click", async ()=>{ try{ await enableMic(); micBtn.textContent = UI.micEnabled ? tr("micOn") : tr("mic"); }catch{ alert("Mic permission denied."); } });
  const hint=el("div","mini"); hint.style.marginTop="8px"; hint.textContent = tr("wakeHint");
  micRow.appendChild(micBtn); micRow.appendChild(hint);
  host.appendChild(micRow);

  const row=el("div","row field");
  const title=el("input"); title.placeholder="Title";
  const style=el("input"); style.placeholder="Style";
  row.appendChild(title); row.appendChild(style);
  host.appendChild(row);

  const out=el("textarea");
  out.value=buildJingDian10("Untitled", "京典 / Sacred Pop / Cinematic");
  const outWrap=el("div","field"); outWrap.appendChild(out); host.appendChild(outWrap);

  const btnRow=el("div","row field");
  const gen10=el("button","btn"); gen10.textContent="Generate 10-part (京典)";
  gen10.addEventListener("click", ()=>{ out.value=buildJingDian10(title.value, style.value); });
  const genOp=el("button","btn"); genOp.textContent=tr("genOpera");
  genOp.addEventListener("click", ()=>{ out.value=buildMiniOpera(title.value || "Untitled Opera"); });
  btnRow.appendChild(gen10); btnRow.appendChild(genOp);
  host.appendChild(btnRow);

  const actionRow=el("div","row field");
  const copy=el("button","btn"); copy.textContent=tr("copy");
  copy.addEventListener("click", async ()=>{ await navigator.clipboard.writeText(out.value); copy.textContent="Copied"; setTimeout(()=>copy.textContent=tr("copy"),900); });
  const exportBtn=el("button","btn"); exportBtn.textContent=tr("export");
  exportBtn.addEventListener("click", ()=>{
    const blob=new Blob([out.value],{type:"text/plain;charset=utf-8"});
    const a=document.createElement("a");
    a.href=URL.createObjectURL(blob);
    a.download=(title.value||"cssstudio_lyric")+".txt";
    a.click(); URL.revokeObjectURL(a.href);
  });
  const saveBtn=el("button","btn"); saveBtn.textContent=tr("addWork");
  saveBtn.addEventListener("click", async ()=>{
    await apiPost("/api/works/add",{type:"lyric",title:title.value||"Lyric",payload:{text:out.value,style:style.value||""}});
    openPanel("works");
  });
  actionRow.appendChild(copy); actionRow.appendChild(exportBtn); actionRow.appendChild(saveBtn);
  host.appendChild(actionRow);
}

function renderTemplates(host){
  panelHeader(host, tr("templates"), "Template hub (placeholder, extensible)");
  const box=el("div","field");
  box.innerHTML=`<div class="mini">Future: lyric structures, opera schemas, stage directions templates.</div>`;
  host.appendChild(box);
}
function renderSuno(host){
  panelHeader(host, tr("suno"), "Reserved panel: Suno API connector (future)");
  const box=el("div","field");
  box.innerHTML=`<div class="mini">Future: send Title/Style/Lyrics to Suno → generate → save result to Works.</div>`;
  host.appendChild(box);
}

async function renderWorks(host){
  panelHeader(host, tr("works"), "Your saved songs / operas / voice captures");
  const r=await apiGet("/api/works");
  const list=el("div","field");
  if (!r || !r.ok){ list.textContent="Failed to load works."; host.appendChild(list); return; }
  if (!r.works.length){ list.innerHTML=`<div class="mini">No works yet. Use Studio / Lyric / Listen.</div>`; host.appendChild(list); return; }
  r.works.forEach((w)=>{
    const card=el("div");
    card.style.padding="10px 12px";
    card.style.border="1px solid rgba(255,255,255,.08)";
    card.style.borderRadius="12px";
    card.style.marginTop="10px";
    card.style.background="rgba(0,0,0,.22)";
    card.innerHTML=`
      <div style="display:flex;justify-content:space-between;gap:10px;">
        <div>
          <div style="font-weight:700">${w.title}</div>
          <div class="mini">${w.type} · ${new Date(w.createdAt).toLocaleString()}</div>
        </div>
        <button class="btn mini">Open</button>
      </div>`;
    card.querySelector("button").addEventListener("click", ()=>{
      const text = (w.payload && (w.payload.text || w.payload.song || w.payload.opera)) ? (w.payload.text || w.payload.song || w.payload.opera) : JSON.stringify(w.payload,null,2);
      const ta=el("textarea"); ta.value=String(text||"");
      modal(w.title, ta);
    });
    list.appendChild(card);
  });
  host.appendChild(list);
}

function renderSettings(host){
  panelHeader(host, tr("settings"), "All parameterized. Saved per user. (Basic + Advanced)");
  const row1=el("div","row field");
  const brand=el("input"); brand.value=ME.settings.site.brandName||"CSS Studio";
  const tagline=el("input"); tagline.value=ME.settings.site.tagline||"";
  row1.appendChild(brand); row1.appendChild(tagline);
  host.appendChild(row1);

  const row2=el("div","row field");
  const wake=el("input"); wake.value=ME.settings.site.wakeWord||"CSS";
  const accent=el("input"); accent.value=ME.settings.site.accentColor||"#00ff3a";
  row2.appendChild(wake); row2.appendChild(accent);
  host.appendChild(row2);

  const row3=el("div","row field");
  const aura=el("input"); aura.type="number"; aura.min="6"; aura.max="60"; aura.value=(ME.settings.visuals.aura||18);
  const ringStroke=el("input"); ringStroke.type="number"; ringStroke.min="4"; ringStroke.max="18"; ringStroke.value=(ME.settings.visuals.ringStroke||9);
  row3.appendChild(aura); row3.appendChild(ringStroke);
  host.appendChild(row3);

  const row4=el("div","row field");
  const micBuf=el("input"); micBuf.type="number"; micBuf.min="5"; micBuf.max="60";
  micBuf.value=(ME.settings.advanced&&ME.settings.advanced.micBufferSeconds)||20;
  const maxWorks=el("input"); maxWorks.type="number"; maxWorks.min="50"; maxWorks.max="2000";
  maxWorks.value=(ME.settings.advanced&&ME.settings.advanced.maxWorks)||200;
  row4.appendChild(micBuf); row4.appendChild(maxWorks);
  host.appendChild(row4);

  const row5=el("div","row field");
  const save=el("button","btn"); save.textContent="Save";
  save.addEventListener("click", async ()=>{
    const patch={
      site:{ brandName:brand.value, tagline:tagline.value, wakeWord:wake.value, accentColor:accent.value },
      visuals:{ aura:Number(aura.value||18), ringStroke:Number(ringStroke.value||9) },
      advanced:{ micBufferSeconds:Number(micBuf.value||20), maxWorks:Number(maxWorks.value||200) }
    };
    const r=await apiPost("/api/settings/save", patch);
    if (r && r.ok){ await boot(); openPanel("settings"); }
  });
  const close=el("button","btn"); close.textContent=tr("close");
  close.addEventListener("click", closePanel);
  row5.appendChild(save); row5.appendChild(close);
  host.appendChild(row5);
}

function renderIntegrations(host){
  panelHeader(host, tr("integrations"), "Reserved interfaces: more socials, more templates, AI pipelines");
  const box=el("div","field");
  box.innerHTML=`<div class="mini">
    Hooks planned:
    <ul>
      <li>More social providers (Apple/X/LinkedIn/Weibo...)</li>
      <li>More lyric structures (Du-style variants, opera scene schemas)</li>
      <li>Audio/video generators</li>
      <li>Suno API connector</li>
    </ul>
  </div>`;
  host.appendChild(box);
}

function renderSubscribe(host){
  panelHeader(host, tr("subscribe"), "Get updates");
  const email=el("input"); email.placeholder="email@example.com";
  const btn=el("button","btn"); btn.textContent="Submit";
  btn.addEventListener("click", async ()=>{
    const r=await apiPost("/api/subscribe",{email:email.value});
    btn.textContent=(r&&r.ok)?"OK":"Error";
    setTimeout(()=>btn.textContent="Submit",1000);
  });
  const f=el("div","field"); f.appendChild(email); f.appendChild(btn); host.appendChild(f);
}

function renderFeedback(host){
  panelHeader(host, tr("feedback"), "Tell us anything");
  const contact=el("input"); contact.placeholder="Contact (optional)";
  const msg=el("textarea"); msg.placeholder="Message...";
  const btn=el("button","btn"); btn.textContent="Send";
  btn.addEventListener("click", async ()=>{
    const r=await apiPost("/api/feedback",{contact:contact.value,message:msg.value});
    btn.textContent=(r&&r.ok)?"Sent":"Error";
    setTimeout(()=>btn.textContent="Send",1000);
  });
  const f=el("div","field"); f.appendChild(contact); f.appendChild(msg); f.appendChild(btn); host.appendChild(f);
}

/* -------------------- Boot -------------------- */
async function boot(){
  ME = await apiGet("/api/me");
  if (!ME) ME={loggedIn:false,user:null,settings:null};

  UI.lang = localStorage.getItem("css_lang") || (ME.settings && ME.settings.uiLanguage) || "en";
  $("#langBtn").textContent = UI.lang.toUpperCase();

  ME.settings = ME.settings || { site:{}, visuals:{}, advanced:{} };
  UI.wakeWord = (ME.settings.site && ME.settings.site.wakeWord) ? ME.settings.site.wakeWord : "CSS";
  UI.micBufSec = (ME.settings.advanced && ME.settings.advanced.micBufferSeconds) || 20;

  $("#tagline").textContent = (ME.settings.site && ME.settings.site.tagline) || $("#tagline").textContent;
  $("#logoMain").textContent = (ME.settings.site && ME.settings.site.logoMainText) || "CSS";
  $("#logoSub").textContent = (ME.settings.site && ME.settings.site.logoSubText) || "STUDIO";
  document.documentElement.style.setProperty("--accent", (ME.settings.site && ME.settings.site.accentColor) || "#00ff3a");

  document.documentElement.style.setProperty("--aura", String(ME.settings.visuals.aura || 18));
  document.documentElement.style.setProperty("--ring-stroke", String(ME.settings.visuals.ringStroke || 9));
  document.documentElement.style.setProperty("--ring-glow", String(ME.settings.visuals.ringGlow || 18));

  $("#userBtn").textContent = ME.loggedIn ? ((ME.user&&ME.user.name)?(ME.user.name+" ▾"):"User ▾") : (tr("login")+" ▾");
  setTopbarMode();

  closePanel();
  renderMenu();
  applyAudioToLogo(UI.audioLevel);
}

function initEvents(){
  $("#langBtn").addEventListener("click", renderLanguagePicker);
  $("#userBtn").addEventListener("click", (e)=>{ e.stopPropagation(); UI.menuOpen?closeMenu():openMenu(); });
  document.addEventListener("click", ()=>{
    if (!ME.loggedIn) showTopbarFor5s();
    closeMenu();
  });
  $("#menu").addEventListener("click", (e)=> e.stopPropagation());
  $("#modalClose").addEventListener("click", closeModal);
  $("#modal").addEventListener("click", (e)=>{ if (e.target.id==="modal") closeModal(); });

  $("#main").addEventListener("click", ()=> showTopbarFor5s());

  // CSS logo click: generate without audio
  $("#logoBtn").addEventListener("click", async (e)=>{
    e.preventDefault();
    if (!ME.loggedIn){ showTopbarFor5s(); return; }
    await autoGenerateFromVoice(0);
  });
}

initEvents();
boot();
