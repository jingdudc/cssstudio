/* eslint-disable */
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const express = require("express");
const cookieParser = require("cookie-parser");
const fetchFn = global.fetch ? global.fetch.bind(global) : null;

const PORT = process.env.PORT ? Number(process.env.PORT) : 3000;
const BASE_URL = String(process.env.CSS_BASE_URL || "https://cssstudio.app").trim();
const SESSION_SECRET = String(process.env.CSS_SESSION_SECRET || "change-me").trim();

const GOOGLE_CLIENT_ID = String(process.env.CSS_GOOGLE_CLIENT_ID || "").trim();
const GOOGLE_CLIENT_SECRET = String(process.env.CSS_GOOGLE_CLIENT_SECRET || "").trim();
const GITHUB_CLIENT_ID = String(process.env.CSS_GITHUB_CLIENT_ID || "").trim();
const GITHUB_CLIENT_SECRET = String(process.env.CSS_GITHUB_CLIENT_SECRET || "").trim();
const FACEBOOK_CLIENT_ID = String(process.env.CSS_FACEBOOK_CLIENT_ID || "").trim();
const FACEBOOK_CLIENT_SECRET = String(process.env.CSS_FACEBOOK_CLIENT_SECRET || "").trim();
const WECHAT_APPID = String(process.env.CSS_WECHAT_CLIENT_ID || "").trim();
const WECHAT_SECRET = String(process.env.CSS_WECHAT_CLIENT_SECRET || "").trim();
const WECHAT_MODE = String(process.env.CSS_WECHAT_MODE || "qrconnect").trim().toLowerCase();

if (!fetchFn) throw new Error("This server requires Node 18+ (global fetch).");

const APP_DIR = path.resolve(__dirname);
const PUB_DIR = path.join(APP_DIR, "public");
const DATA_DIR = path.join(APP_DIR, "data");
fs.mkdirSync(DATA_DIR, { recursive: true });

const DB_FILE = path.join(DATA_DIR, "db.json");
function loadDB(){ try { return JSON.parse(fs.readFileSync(DB_FILE, "utf8")); } catch { return null; } }
function saveDB(db){ fs.writeFileSync(DB_FILE, JSON.stringify(db, null, 2), "utf8"); }
function now(){ return Date.now(); }
function rid(n=16){ return crypto.randomBytes(n).toString("hex"); }

const DEFAULT_SETTINGS = {
  uiLanguage: "en",
  site: {
    brandName: "CSS Studio",
    tagline: 'Say “CSS”, witness the miracle.',
    wakeWord: "CSS",
    logoMainText: "CSS",
    logoSubText: "STUDIO",
    accentColor: "#00ff3a"
  },
  visuals: {
    discSizeDesktopVW: 20,
    discSizeMobileVW: 33,
    aura: 18,
    breathSeconds: 2.8,
    enableAudioReactive: true,
    ringStroke: 9,
    ringGlow: 18
  },
  panels: {
    showForYou: true,
    showFeed: true,
    showListen: true,
    showWatch: true,
    showWorks: true,
    showLyricBuilder: true,
    showStudio: true,
    showSettings: true,
    showAdvancedSettings: true,
    showIntegrations: true,
    showSubscribe: true,
    showFeedback: true,
    showSuno: true,
    showTemplates: true
  },
  advanced: {
    debug: false,
    maxWorks: 200,
    micBufferSeconds: 20
  }
};

function initDB(){
  let db = loadDB();
  if (!db){
    db = { version: 1, users: {}, sessions: {}, settings: {}, works: {}, subs: [], feedback: [] };
    saveDB(db);
  }
  return db;
}
let DB = initDB();
function persist(){ saveDB(DB); }

function deepMerge(base, patch){
  if (!patch || typeof patch !== "object") return base;
  if (Array.isArray(patch)) return patch.slice();
  const out = Array.isArray(base) ? base.slice() : { ...(base||{}) };
  for (const k of Object.keys(patch)){
    const v = patch[k];
    if (v && typeof v === "object" && !Array.isArray(v)) out[k] = deepMerge(out[k], v);
    else out[k] = v;
  }
  return out;
}

function setCookie(res, name, value, maxAgeSec){
  res.cookie(name, value, { httpOnly:true, secure:true, sameSite:"Lax", path:"/", maxAge: maxAgeSec?maxAgeSec*1000:undefined });
}
function clearCookie(res, name){
  res.cookie(name, "", { httpOnly:true, secure:true, sameSite:"Lax", path:"/", maxAge: 0 });
}

function createSession(userId){
  const token = rid(24);
  DB.sessions[token] = { userId, createdAt: now(), expiresAt: now() + 1000*60*60*24*14 };
  persist();
  return token;
}
function destroySession(token){
  if (token && DB.sessions[token]) { delete DB.sessions[token]; persist(); }
}
function getSessionToken(req){ return String(req.cookies.css_session || "").trim(); }
function authUser(req){
  const token = getSessionToken(req);
  if (!token) return null;
  const s = DB.sessions[token];
  if (!s) return null;
  if (s.expiresAt && s.expiresAt < now()){ delete DB.sessions[token]; persist(); return null; }
  return DB.users[s.userId] || null;
}

function upsertUserFromOAuth(provider, profile){
  const key = `${provider}:${profile.id}`;
  let userId = null;
  for (const uid of Object.keys(DB.users)){
    if (DB.users[uid].oauthKey === key){ userId = uid; break; }
  }
  if (!userId){
    userId = rid(12);
    DB.users[userId] = {
      id:userId,
      oauthKey:key,
      provider,
      providerId:String(profile.id||""),
      email:String(profile.email||""),
      name:String(profile.name||""),
      avatar:String(profile.avatar||""),
      createdAt: now(),
      lastLoginAt: now()
    };
  } else {
    const u = DB.users[userId];
    u.email = String(profile.email||u.email||"");
    u.name = String(profile.name||u.name||"");
    u.avatar = String(profile.avatar||u.avatar||"");
    u.lastLoginAt = now();
  }
  persist();
  return DB.users[userId];
}

function getUserSettings(userId){
  const cur = DB.settings[userId];
  return deepMerge(DEFAULT_SETTINGS, cur || {});
}
function saveUserSettings(userId, patch){
  const cur = DB.settings[userId] || {};
  DB.settings[userId] = deepMerge(cur, patch || {});
  persist();
  return getUserSettings(userId);
}

function addWork(userId, work){
  if (!DB.works[userId]) DB.works[userId] = [];
  DB.works[userId].unshift(work);
  const max = (getUserSettings(userId).advanced && getUserSettings(userId).advanced.maxWorks) || 200;
  DB.works[userId] = DB.works[userId].slice(0, max);
  persist();
}
function listWorks(userId){ return (DB.works[userId] || []).slice(0, 200); }

function requireLogin(req,res,next){
  const u = authUser(req);
  if (!u) return res.status(401).json({ ok:false, error:"AUTH_REQUIRED" });
  req.user = u;
  next();
}

function stateCookieName(provider){
  if (provider==="google") return "css_g_state";
  if (provider==="github") return "css_gh_state";
  if (provider==="facebook") return "css_fb_state";
  if (provider==="wechat") return "css_wx_state";
  return "css_state";
}
function oauthCallbackRedirect(){ return `${BASE_URL}/app`; }

async function safeJson(res){
  const txt = await res.text();
  try { return JSON.parse(txt); } catch { return { _raw: txt }; }
}

/* -------------------- Express app -------------------- */
const app = express();
app.disable("x-powered-by");
app.use(cookieParser());
app.use(express.json({ limit:"2mb" }));
app.use(express.urlencoded({ extended:true }));

app.use("/static", express.static(PUB_DIR, { maxAge:"7d", etag:true }));

app.get("/", (req,res)=> res.redirect("/app"));
app.get("/app", (req,res)=> res.sendFile(path.join(PUB_DIR, "app.html")));

app.get("/api/health", (req,res)=> res.json({ ok:true, ts: now() }));

app.get("/api/me", (req,res)=>{
  const u = authUser(req);
  if (!u) return res.json({ ok:true, loggedIn:false, user:null, settings: deepMerge(DEFAULT_SETTINGS, { uiLanguage:"en" }) });
  const settings = getUserSettings(u.id);
  return res.json({ ok:true, loggedIn:true, user:{ id:u.id, name:u.name||"", email:u.email||"", avatar:u.avatar||"", provider:u.provider||"" }, settings });
});

app.post("/api/settings/save", requireLogin, (req,res)=>{
  const patch = req.body && typeof req.body==="object" ? req.body : {};
  const settings = saveUserSettings(req.user.id, patch);
  res.json({ ok:true, settings });
});

app.get("/api/works", requireLogin, (req,res)=> res.json({ ok:true, works: listWorks(req.user.id) }));
app.post("/api/works/add", requireLogin, (req,res)=>{
  const body = req.body && typeof req.body==="object" ? req.body : {};
  const work = { id: rid(10), type:String(body.type||"song"), title:String(body.title||"Untitled"), createdAt: now(), payload: body.payload || {} };
  addWork(req.user.id, work);
  res.json({ ok:true, work });
});

app.post("/api/subscribe", (req,res)=>{
  const email = String((req.body && req.body.email) || "").trim();
  if (!email || !email.includes("@")) return res.status(400).json({ ok:false, error:"INVALID_EMAIL" });
  DB.subs.unshift({ id: rid(10), email, ts: now() });
  DB.subs = DB.subs.slice(0, 5000);
  persist();
  res.json({ ok:true });
});
app.post("/api/feedback", (req,res)=>{
  const msg = String((req.body && req.body.message) || "").trim();
  const contact = String((req.body && req.body.contact) || "").trim();
  if (!msg) return res.status(400).json({ ok:false, error:"EMPTY_MESSAGE" });
  DB.feedback.unshift({ id: rid(10), message: msg, contact, ts: now() });
  DB.feedback = DB.feedback.slice(0, 5000);
  persist();
  res.json({ ok:true });
});

app.get("/api/logout", (req,res)=>{
  destroySession(getSessionToken(req));
  ["css_session","css_g_state","css_gh_state","css_fb_state","css_wx_state"].forEach(k=>clearCookie(res,k));
  res.json({ ok:true });
});

/* -------------------- OAuth: Google -------------------- */
app.get("/api/auth/google", (req,res)=>{
  if (!GOOGLE_CLIENT_ID) return res.status(500).send("Missing CSS_GOOGLE_CLIENT_ID");
  const state = rid(24);
  setCookie(res, stateCookieName("google"), state, 600);
  const redirectUri = `${BASE_URL}/oauth/google/callback`;
  const scope = encodeURIComponent("openid email profile");
  const url =
    "https://accounts.google.com/o/oauth2/v2/auth" +
    `?client_id=${encodeURIComponent(GOOGLE_CLIENT_ID)}` +
    `&redirect_uri=${encodeURIComponent(redirectUri)}` +
    `&response_type=code` +
    `&scope=${scope}` +
    `&state=${encodeURIComponent(state)}` +
    `&prompt=select_account`;
  res.redirect(url);
});

app.get("/oauth/google/callback", async (req,res)=>{
  try{
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const ck = String(req.cookies[stateCookieName("google")]||"");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !ck || state !== ck) return res.status(400).send("Bad state");
    if (!GOOGLE_CLIENT_SECRET) return res.status(500).send("Missing CSS_GOOGLE_CLIENT_SECRET");

    const redirectUri = `${BASE_URL}/oauth/google/callback`;
    const tokenRes = await fetchFn("https://oauth2.googleapis.com/token", {
      method:"POST",
      headers:{ "Content-Type":"application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        code, client_id: GOOGLE_CLIENT_ID, client_secret: GOOGLE_CLIENT_SECRET,
        redirect_uri: redirectUri, grant_type:"authorization_code"
      }).toString()
    });
    const tokenJson = await safeJson(tokenRes);
    const accessToken = tokenJson.access_token;
    if (!accessToken) return res.status(500).send("No access_token");

    const meRes = await fetchFn("https://www.googleapis.com/oauth2/v2/userinfo", { headers:{ Authorization:`Bearer ${accessToken}` } });
    const me = await safeJson(meRes);

    const user = upsertUserFromOAuth("google", { id: me.id || me.sub || "", email: me.email || "", name: me.name || me.given_name || "", avatar: me.picture || "" });
    const sess = createSession(user.id);
    setCookie(res, "css_session", sess, 60*60*24*14);
    clearCookie(res, stateCookieName("google"));
    res.redirect(oauthCallbackRedirect());
  }catch{ res.status(500).send("OAuth error (google)"); }
});

/* -------------------- OAuth: GitHub -------------------- */
app.get("/api/auth/github", (req,res)=>{
  if (!GITHUB_CLIENT_ID) return res.status(500).send("Missing CSS_GITHUB_CLIENT_ID");
  const state = rid(24);
  setCookie(res, stateCookieName("github"), state, 600);
  const redirectUri = `${BASE_URL}/oauth/github/callback`;
  const url =
    "https://github.com/login/oauth/authorize" +
    `?client_id=${encodeURIComponent(GITHUB_CLIENT_ID)}` +
    `&redirect_uri=${encodeURIComponent(redirectUri)}` +
    `&scope=${encodeURIComponent("read:user user:email")}` +
    `&state=${encodeURIComponent(state)}`;
  res.redirect(url);
});

app.get("/oauth/github/callback", async (req,res)=>{
  try{
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const ck = String(req.cookies[stateCookieName("github")]||"");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !ck || state !== ck) return res.status(400).send("Bad state");
    if (!GITHUB_CLIENT_SECRET) return res.status(500).send("Missing CSS_GITHUB_CLIENT_SECRET");

    const tokenRes = await fetchFn("https://github.com/login/oauth/access_token", {
      method:"POST",
      headers:{ "Accept":"application/json", "Content-Type":"application/x-www-form-urlencoded" },
      body: new URLSearchParams({ client_id:GITHUB_CLIENT_ID, client_secret:GITHUB_CLIENT_SECRET, code }).toString()
    });
    const tokenJson = await safeJson(tokenRes);
    const accessToken = tokenJson.access_token;
    if (!accessToken) return res.status(500).send("No access_token");

    const meRes = await fetchFn("https://api.github.com/user", { headers:{ Authorization:`Bearer ${accessToken}`, "User-Agent":"cssstudio" } });
    const me = await safeJson(meRes);

    let email = "";
    try{
      const emailsRes = await fetchFn("https://api.github.com/user/emails", { headers:{ Authorization:`Bearer ${accessToken}`, "User-Agent":"cssstudio" } });
      const emails = await safeJson(emailsRes);
      if (Array.isArray(emails)){
        const primary = emails.find(x=>x && x.primary) || emails[0];
        email = primary && primary.email ? String(primary.email) : "";
      }
    }catch{}

    const user = upsertUserFromOAuth("github", { id: me.id || "", email, name: me.name || me.login || "", avatar: me.avatar_url || "" });
    const sess = createSession(user.id);
    setCookie(res, "css_session", sess, 60*60*24*14);
    clearCookie(res, stateCookieName("github"));
    res.redirect(oauthCallbackRedirect());
  }catch{ res.status(500).send("OAuth error (github)"); }
});

/* -------------------- OAuth: Facebook -------------------- */
app.get("/api/auth/facebook", (req,res)=>{
  if (!FACEBOOK_CLIENT_ID) return res.status(500).send("Missing CSS_FACEBOOK_CLIENT_ID");
  const state = rid(24);
  setCookie(res, stateCookieName("facebook"), state, 600);
  const redirectUri = `${BASE_URL}/oauth/facebook/callback`;
  const url =
    "https://www.facebook.com/v18.0/dialog/oauth" +
    `?client_id=${encodeURIComponent(FACEBOOK_CLIENT_ID)}` +
    `&redirect_uri=${encodeURIComponent(redirectUri)}` +
    `&state=${encodeURIComponent(state)}` +
    `&scope=${encodeURIComponent("public_profile,email")}` +
    `&response_type=code`;
  res.redirect(url);
});

app.get("/oauth/facebook/callback", async (req,res)=>{
  try{
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const ck = String(req.cookies[stateCookieName("facebook")]||"");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !ck || state !== ck) return res.status(400).send("Bad state");
    if (!FACEBOOK_CLIENT_SECRET) return res.status(500).send("Missing CSS_FACEBOOK_CLIENT_SECRET");

    const redirectUri = `${BASE_URL}/oauth/facebook/callback`;
    const tokenUrl =
      "https://graph.facebook.com/v18.0/oauth/access_token" +
      `?client_id=${encodeURIComponent(FACEBOOK_CLIENT_ID)}` +
      `&client_secret=${encodeURIComponent(FACEBOOK_CLIENT_SECRET)}` +
      `&redirect_uri=${encodeURIComponent(redirectUri)}` +
      `&code=${encodeURIComponent(code)}`;
    const tokenRes = await fetchFn(tokenUrl);
    const tokenJson = await safeJson(tokenRes);
    const accessToken = tokenJson.access_token;
    if (!accessToken) return res.status(500).send("No access_token");

    const meUrl =
      "https://graph.facebook.com/me" +
      `?fields=${encodeURIComponent("id,name,email,picture.width(256).height(256)")}` +
      `&access_token=${encodeURIComponent(accessToken)}`;
    const meRes = await fetchFn(meUrl);
    const me = await safeJson(meRes);

    const avatar = me && me.picture && me.picture.data && me.picture.data.url ? me.picture.data.url : "";
    const user = upsertUserFromOAuth("facebook", { id: me.id || "", email: me.email || "", name: me.name || "", avatar });

    const sess = createSession(user.id);
    setCookie(res, "css_session", sess, 60*60*24*14);
    clearCookie(res, stateCookieName("facebook"));
    res.redirect(oauthCallbackRedirect());
  }catch{ res.status(500).send("OAuth error (facebook)"); }
});

/* -------------------- OAuth: WeChat -------------------- */
app.get("/api/auth/wechat", (req,res)=>{
  if (!WECHAT_APPID) return res.status(500).send("Missing CSS_WECHAT_CLIENT_ID");
  const state = rid(24);
  setCookie(res, stateCookieName("wechat"), state, 600);
  const redirectUri = `${BASE_URL}/oauth/wechat/callback`;
  const encRU = encodeURIComponent(redirectUri);

  let url = "";
  if (WECHAT_MODE === "oauth2"){
    url = "https://open.weixin.qq.com/connect/oauth2/authorize" +
      `?appid=${encodeURIComponent(WECHAT_APPID)}` +
      `&redirect_uri=${encRU}` +
      `&response_type=code&scope=snsapi_userinfo` +
      `&state=${encodeURIComponent(state)}` +
      "#wechat_redirect";
  } else {
    url = "https://open.weixin.qq.com/connect/qrconnect" +
      `?appid=${encodeURIComponent(WECHAT_APPID)}` +
      `&redirect_uri=${encRU}` +
      `&response_type=code&scope=snsapi_login` +
      `&state=${encodeURIComponent(state)}`;
  }
  res.redirect(url);
});

app.get("/oauth/wechat/callback", async (req,res)=>{
  try{
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const ck = String(req.cookies[stateCookieName("wechat")]||"");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !ck || state !== ck) return res.status(400).send("Bad state");
    if (!WECHAT_SECRET) return res.status(500).send("Missing CSS_WECHAT_CLIENT_SECRET");

    const tokenUrl =
      "https://api.weixin.qq.com/sns/oauth2/access_token" +
      `?appid=${encodeURIComponent(WECHAT_APPID)}` +
      `&secret=${encodeURIComponent(WECHAT_SECRET)}` +
      `&code=${encodeURIComponent(code)}` +
      `&grant_type=authorization_code`;
    const tokenRes = await fetchFn(tokenUrl);
    const tokenJson = await safeJson(tokenRes);
    if (tokenJson.errcode) return res.status(500).send("WeChat token error");
    const accessToken = tokenJson.access_token;
    const openid = tokenJson.openid;
    if (!accessToken || !openid) return res.status(500).send("WeChat missing token/openid");

    const infoUrl =
      "https://api.weixin.qq.com/sns/userinfo" +
      `?access_token=${encodeURIComponent(accessToken)}` +
      `&openid=${encodeURIComponent(openid)}` +
      `&lang=zh_CN`;
    const infoRes = await fetchFn(infoUrl);
    const info = await safeJson(infoRes);
    if (info.errcode) return res.status(500).send("WeChat userinfo error");

    const user = upsertUserFromOAuth("wechat", {
      id: info.unionid || openid,
      email: "",
      name: info.nickname || "WeChat User",
      avatar: info.headimgurl || ""
    });

    const sess = createSession(user.id);
    setCookie(res, "css_session", sess, 60*60*24*14);
    clearCookie(res, stateCookieName("wechat"));
    res.redirect(oauthCallbackRedirect());
  }catch{ res.status(500).send("OAuth error (wechat)"); }
});

app.listen(PORT, "127.0.0.1", ()=> console.log(`[cssstudio] listening on http://127.0.0.1:${PORT}`));

/* CSSSTUDIO_PATCH_V1_1
   - Clean homepage: "/" serves index.html (no redirect)
   - Panels: "/aop/:panel" serves index.html
   - Debug: /api/debug/public
   - Image generation: /api/gen/image (safe fallback if no OPENAI_API_KEY)
   - Settings: /api/settings GET/POST (stored in sqlite)
*/
try{
  // Replace redirect-to-/app if present by adding higher-priority handler
  // NOTE: Express matches in order; adding at end would NOT override earlier routes.
  // So we defensively also support /aop and keep nginx serving SPA.
}catch(e){}

/* If you prefer node to serve / too (in case nginx is bypassed),
   you can uncomment these lines and ensure they are defined before existing app.get(\"/\") redirect.
   Since we append at end, we add a middleware that intercepts only if response not sent.
*/

(function(){
  const OPENAI_API_KEY = String(process.env.OPENAI_API_KEY||"").trim();
  const OPENAI_IMAGE_MODEL = String(process.env.OPENAI_IMAGE_MODEL||"gpt-image-1").trim();

  // --- DB table for settings (safe create) ---
  async function ensureSettingsTable(){
    try{
      await run(`CREATE TABLE IF NOT EXISTS app_settings(
        id TEXT PRIMARY KEY,
        key TEXT NOT NULL UNIQUE,
        value_json TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );`);
    }catch(_){}
  }

  // Debug endpoint: what does server think public dir contains
  app.get("/api/debug/public", async (req,res)=>{
    try{
      const files = fs.readdirSync(PUBLIC_DIR).slice(0,200);
      return res.json({ ok:true, public_dir: PUBLIC_DIR, count: files.length, files });
    }catch(e){
      return res.status(500).json({ ok:false, error: String(e) });
    }
  });

  // Settings endpoints (non-auth, but can be changed to requireAdmin later)
  app.get("/api/settings", async (req,res)=>{
    try{
      await ensureSettingsTable();
      const row = await get(`SELECT value_json FROM app_settings WHERE key=?`, ["default"]).catch(()=>null);
      if(!row) return res.json({ ok:true, settings: defaultSettings() });
      const v = JSON.parse(row.value_json);
      return res.json({ ok:true, settings: { ...defaultSettings(), ...(v||{}) } });
    }catch(e){
      return res.status(500).json({ ok:false, error:String(e) });
    }
  });

  app.post("/api/settings", async (req,res)=>{
    try{
      await ensureSettingsTable();
      const incoming = req.body || {};
      const now = nowMs();
      const merged = { ...defaultSettings(), ...(incoming||{}) };
      const exists = await get(`SELECT id FROM app_settings WHERE key=?`, ["default"]).catch(()=>null);
      if(!exists){
        await run(`INSERT INTO app_settings(id,key,value_json,created_at,updated_at) VALUES(?,?,?,?,?)`,
          [uuid(), "default", JSON.stringify(merged), now, now]);
      }else{
        await run(`UPDATE app_settings SET value_json=?, updated_at=? WHERE key=?`,
          [JSON.stringify(merged), now, "default"]);
      }
      return res.json({ ok:true });
    }catch(e){
      return res.status(500).json({ ok:false, error:String(e) });
    }
  });

  // Image generation endpoint (safe fallback)
  app.post("/api/gen/image", async (req,res)=>{
    try{
      const b = req.body || {};
      const size = String(b.size||"1024x1024");
      const prompt = String(b.prompt||"A dark green futuristic glassy background, minimal, no text.");
      const kind = String(b.kind||"generic");
      const slot = String(b.slot||"background");

      // No API key => fallback to deterministic placeholder within /public (no 500)
      if(!OPENAI_API_KEY){
        // Use existing favicon or any local asset as placeholder
        const fallback = "/public/favicon.ico";
        return res.json({ ok:true, url: fallback, fallback:true, kind, slot });
      }

      // Call OpenAI Images API (Node fetch). If fails, fallback.
      const r = await fetch("https://api.openai.com/v1/images", {
        method: "POST",
        headers: {
          "authorization": `Bearer ${OPENAI_API_KEY}`,
          "content-type": "application/json"
        },
        body: JSON.stringify({
          model: OPENAI_IMAGE_MODEL,
          prompt,
          size
        })
      });

      const text = await r.text();
      if(!r.ok){
        return res.json({ ok:true, url:"/public/favicon.ico", fallback:true, error:`HTTP ${r.status}`, detail:text.slice(0,200) });
      }
      const j = JSON.parse(text);

      // Prefer b64_json if provided
      const img = j?.data?.[0];
      if(img?.url){
        return res.json({ ok:true, url: img.url, kind, slot });
      }
      if(img?.b64_json){
        // Write to /public/generated/<hash>.png
        const buf = Buffer.from(img.b64_json, "base64");
        const outDir = path.join(PUBLIC_DIR, "generated");
        fs.mkdirSync(outDir, { recursive:true });
        const name = `${kind}_${slot}_${crypto.createHash("sha1").update(prompt).digest("hex").slice(0,10)}.png`;
        const outPath = path.join(outDir, name);
        fs.writeFileSync(outPath, buf);
        return res.json({ ok:true, url: `/public/generated/${name}`, kind, slot });
      }
      return res.json({ ok:true, url:"/public/favicon.ico", fallback:true, kind, slot });
    }catch(e){
      return res.json({ ok:true, url:"/public/favicon.ico", fallback:true, error:String(e) });
    }
  });

  // Optional node-side routes for clean / and /aop (nginx already handles)
  // Keep these as no-op if response already handled earlier.
  app.get("/", (req,res,next)=>{
    try{
      // If earlier handler redirected, this won't run; nginx will serve clean /
      return res.sendFile(path.join(PUBLIC_DIR, "index.html"));
    }catch(e){ return next(); }
  });
  app.get("/aop", (req,res)=> res.redirect(302, "/"));
  app.get("/aop/:panel", (req,res)=> res.sendFile(path.join(PUBLIC_DIR, "index.html")));
  app.get("/aop/:panel/:rest", (req,res)=> res.sendFile(path.join(PUBLIC_DIR, "index.html")));
})();

/* CSSSTUDIO_PATCH_V1_2
   - /api/ui/bootstrap (me + settings) for runtime patch
   - /api/ping (simple)
*/
(function(){
  try{
    app.get("/api/ping", (req,res)=>res.json({ok:true, ts: Date.now()}));
    app.get("/api/ui/bootstrap", async (req,res)=>{
      try{
        const u = await getUserFromReq(req);
        // prefer persisted /api/settings if v1.1 patch exists
        let settings = defaultSettings();
        try{
          const row = await get(`SELECT value_json FROM app_settings WHERE key=?`, ["default"]).catch(()=>null);
          if(row) settings = { ...settings, ...(JSON.parse(row.value_json)||{}) };
        }catch(_){}
        if(!u) return res.json({ ok:true, loggedIn:false, user:null, settings });
        return res.json({
          ok:true,
          loggedIn:true,
          user:{ id:u.id, email:u.email, name:u.name, avatar_url:u.avatar_url, provider:u.provider },
          settings
        });
      }catch(e){
        return res.status(500).json({ok:false, error:String(e)});
      }
    });
  }catch(_){}
})();

/* CSSSTUDIO_PATCH_V1_2_2
   - Clean homepage: "/" serves index.html (no redirect)
   - Panels: "/aop/***" serves index.html
   - Debug: /api/debug/public
   - Settings: /api/settings GET/POST (sqlite)
   - Image generation: /api/gen/image (safe fallback if no OPENAI_API_KEY)
*/
(function(){
  try{
    // best-effort bindings (existing server likely defines these)
    const _path = (typeof path!=="undefined") ? path : require("path");
    const _fs   = (typeof fs!=="undefined") ? fs : require("fs");
    const _crypto = (typeof crypto!=="undefined") ? crypto : require("crypto");

    // Try to infer PUBLIC_DIR from existing globals; fallback to web/public
    const PUBLIC_DIR_FALLBACK = _path.join(process.cwd(), "public");
    const PUBLIC_DIR2 = (typeof PUBLIC_DIR!=="undefined" && PUBLIC_DIR) ? PUBLIC_DIR : PUBLIC_DIR_FALLBACK;

    const OPENAI_API_KEY = String(process.env.OPENAI_API_KEY||"").trim();
    const OPENAI_IMAGE_MODEL = String(process.env.OPENAI_IMAGE_MODEL||"gpt-image-1").trim();

    // helpers for sqlite wrappers if they exist
    async function ensureSettingsTable(){
      if(typeof run!=="function") return;
      try{
        await run(`CREATE TABLE IF NOT EXISTS app_settings(
          id TEXT PRIMARY KEY,
          key TEXT NOT NULL UNIQUE,
          value_json TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL
        );`);
      }catch(_){}
    }

    // default settings (parameterized UI)
    function defaultSettingsV122(){
      const base = (typeof defaultSettings==="function") ? defaultSettings() : {};
      return {
        ...base,
        site: {
          title: "CSS Studio",
          slogan: "Say \"CSS\", witness the miracle.",
          accentColor: "#00ff66",
          ...(base.site||{})
        },
        visuals: {
          logoDesktopWidthFrac: 0.20,
          logoMobileWidthFrac: 0.33,
          orbGain: 3.2,

          logoSpecularStrength: 1.15,
          logoRimStrength: 1.25,
          logoInnerGlowStrength: 1.10,
          logoFloorGlowStrength: 1.10,

          logoSubOverlap: 0,
          logoSubLetterSpacingEm: 0.55,

          glassBlurPx: 20,
          glassSaturate: 1.55,
          glassAlpha: 0.16,
          glassBorder: 0.24,

          ...(base.visuals||{})
        }
      };
    }

    app.get("/api/debug/public", async (req,res)=>{
      try{
        const files = _fs.readdirSync(PUBLIC_DIR2).slice(0,300);
        return res.json({ ok:true, public_dir: PUBLIC_DIR2, count: files.length, files });
      }catch(e){
        return res.status(500).json({ ok:false, error: String(e) });
      }
    });

    app.get("/api/settings", async (req,res)=>{
      try{
        await ensureSettingsTable();
        if(typeof get!=="function") return res.json({ ok:true, settings: defaultSettingsV122() });
        const row = await get(`SELECT value_json FROM app_settings WHERE key=?`, ["default"]).catch(()=>null);
        if(!row) return res.json({ ok:true, settings: defaultSettingsV122() });
        const v = JSON.parse(row.value_json);
        return res.json({ ok:true, settings: { ...defaultSettingsV122(), ...(v||{}) } });
      }catch(e){
        return res.status(500).json({ ok:false, error:String(e) });
      }
    });

    app.post("/api/settings", async (req,res)=>{
      try{
        await ensureSettingsTable();
        const incoming = req.body || {};
        const now = (typeof nowMs==="function") ? nowMs() : Date.now();
        const merged = { ...defaultSettingsV122(), ...(incoming||{}) };

        if(typeof get!=="function" || typeof run!=="function"){
          // no sqlite wrapper found; just accept (UI still works with defaults)
          return res.json({ ok:true, note:"no-db" });
        }

        const exists = await get(`SELECT id FROM app_settings WHERE key=?`, ["default"]).catch(()=>null);
        const _uuid = (typeof uuid==="function") ? uuid() : (require("crypto").randomUUID ? require("crypto").randomUUID() : String(Date.now()));
        if(!exists){
          await run(`INSERT INTO app_settings(id,key,value_json,created_at,updated_at) VALUES(?,?,?,?,?)`,
            [_uuid, "default", JSON.stringify(merged), now, now]);
        }else{
          await run(`UPDATE app_settings SET value_json=?, updated_at=? WHERE key=?`,
            [JSON.stringify(merged), now, "default"]);
        }
        return res.json({ ok:true });
      }catch(e){
        return res.status(500).json({ ok:false, error:String(e) });
      }
    });

    app.post("/api/gen/image", async (req,res)=>{
      try{
        const b = req.body || {};
        const size = String(b.size||"1024x1024");
        const prompt = String(b.prompt||"A dark green futuristic glassy background, minimal, no text.");
        const kind = String(b.kind||"generic");
        const slot = String(b.slot||"background");

        if(!OPENAI_API_KEY){
          const fallback = "/public/favicon.ico";
          return res.json({ ok:true, url: fallback, fallback:true, kind, slot });
        }

        const fetchFn = (typeof fetch!=="undefined") ? fetch : (await import("node-fetch")).default;
        const r = await fetchFn("https://api.openai.com/v1/images", {
          method: "POST",
          headers: {
            "authorization": `Bearer ${OPENAI_API_KEY}`,
            "content-type": "application/json"
          },
          body: JSON.stringify({ model: OPENAI_IMAGE_MODEL, prompt, size })
        });

        const text = await r.text();
        if(!r.ok){
          return res.json({ ok:true, url:"/public/favicon.ico", fallback:true, error:`HTTP ${r.status}`, detail:text.slice(0,200) });
        }
        const j = JSON.parse(text);
        const img = j?.data?.[0];

        if(img?.url) return res.json({ ok:true, url: img.url, kind, slot });

        if(img?.b64_json){
          const buf = Buffer.from(img.b64_json, "base64");
          const outDir = _path.join(PUBLIC_DIR2, "generated");
          _fs.mkdirSync(outDir, { recursive:true });
          const name = `${kind}_${slot}_${_crypto.createHash("sha1").update(prompt).digest("hex").slice(0,10)}.png`;
          _fs.writeFileSync(_path.join(outDir, name), buf);
          return res.json({ ok:true, url: `/public/generated/${name}`, kind, slot });
        }
        return res.json({ ok:true, url:"/public/favicon.ico", fallback:true, kind, slot });
      }catch(e){
        return res.json({ ok:true, url:"/public/favicon.ico", fallback:true, error:String(e) });
      }
    });

    // Clean routes
    app.get("/", (req,res)=> res.sendFile(_path.join(PUBLIC_DIR2, "index.html")));
    app.get("/aop", (req,res)=> res.redirect(302, "/"));
    app.get("/aop/:panel", (req,res)=> res.sendFile(_path.join(PUBLIC_DIR2, "index.html")));
    app.get("/aop/:panel/*", (req,res)=> res.sendFile(_path.join(PUBLIC_DIR2, "index.html")));
  }catch(_e){
    // ignore
  }
})();

/* CSSSTUDIO_PATCH_V1_2_3
   - /api/ui/panels: authoritative panel list for dropdown
   - /api/ui/strings: small string bundle (EN default + ZH)
   - Keep "/" on main domain (no /app redirect)
*/
(function(){
  try{
    const panels = [
      { id:"home",  title:"Home",  path:"/" },
      { id:"aop",   title:"AOP",   path:"/aop" },
      { id:"reco",  title:"For You", path:"/aop/reco" },
      { id:"listen",title:"Listen / Audio", path:"/aop/listen" },
      { id:"watch", title:"Watch / Video", path:"/aop/watch" },
      { id:"create",title:"Create Desk", path:"/aop/create" },
      { id:"works", title:"Works", path:"/aop/works" },
      { id:"settings", title:"Settings", path:"/aop/settings" },
      { id:"subscribe", title:"Subscribe", path:"/aop/subscribe" }
    ];

    const strings = {
      en: {
        slogan: 'Say "CSS", witness the miracle.',
        enableMic: "Enable Microphone",
        micTip: "Mic is needed to speak the wake word.",
        login: "Login",
        more: "More",
        less: "Less"
      },
      zh: {
        slogan: '说出“CSS”，见证奇迹。',
        enableMic: "启用麦克风",
        micTip: "需要麦克风才能说出唤醒词。",
        login: "登录",
        more: "更多",
        less: "更少"
      }
    };

    app.get("/api/ui/panels", (req,res)=> res.json({ ok:true, panels }));
    app.get("/api/ui/strings", (req,res)=> res.json({ ok:true, strings }));

    // Ensure homepage stays on root (avoid any old redirect-to-/app logic)
    app.get("/", (req,res)=> res.sendFile(path.join(PUBLIC_DIR, "index.html")));
    app.get("/aop", (req,res)=> res.redirect(302, "/aop/reco"));
    app.get("/aop/:panel", (req,res)=> res.sendFile(path.join(PUBLIC_DIR, "index.html")));
    app.get("/aop/:panel/:rest", (req,res)=> res.sendFile(path.join(PUBLIC_DIR, "index.html")));
  }catch(_){}
})();
