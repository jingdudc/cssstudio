#!/usr/bin/env bash
set -euo pipefail

### CSS Studio - One Shot Rebuild (Near-Perfect)
### Target: https://cssstudio.app + systemd: cssstudio.service only
### Policy: NEVER edit leaf files manually. Only fix this script.

APP_DIR="/var/www/cssstudio"
WEB_DIR="$APP_DIR/web"
PUB_DIR="$WEB_DIR/public"
DATA_DIR="$WEB_DIR/data"
ENV_DIR="/etc/cssstudio"
ENV_FILE="$ENV_DIR/cssstudio.env"
SVC_FILE="/etc/systemd/system/cssstudio.service"
NGX_AVAIL="/etc/nginx/sites-available/cssstudio.app"
NGX_ENABLED="/etc/nginx/sites-enabled/cssstudio.app"
CERT_DIR="/etc/letsencrypt/live/cssstudio.app"
FULLCHAIN="$CERT_DIR/fullchain.pem"
PRIVKEY="$CERT_DIR/privkey.pem"

say(){ echo -e "[cssstudio] $*"; }
need_root(){ [ "${EUID:-$(id -u)}" -eq 0 ] || { echo "Please run as root (sudo)."; exit 1; }; }

install_pkgs(){
  say "Installing packages..."
  apt-get update -y >/dev/null
  apt-get install -y nginx curl ca-certificates >/dev/null
  if ! command -v node >/dev/null 2>&1; then
    say "Node not found. Please install Node 20+ then re-run."
    exit 1
  fi
  if ! command -v npm >/dev/null 2>&1; then
    say "npm not found. Please install npm then re-run."
    exit 1
  fi
}

ensure_dirs(){
  say "Preparing dirs..."
  mkdir -p "$WEB_DIR" "$PUB_DIR" "$DATA_DIR" "$ENV_DIR"
  chown -R www-data:www-data "$APP_DIR" || true
  chmod -R 755 "$APP_DIR" || true
}

write_env(){
  say "Writing $ENV_FILE (will NOT overwrite existing file if present)..."
  if [ ! -f "$ENV_FILE" ]; then
    cat >"$ENV_FILE" <<'EOF'
# CSS Studio env (ONLY source of truth)
NODE_ENV=production
PORT=3000
CSS_BASE_URL=https://cssstudio.app
CSS_SESSION_SECRET=change-me-please

# OAuth - Google
CSS_GOOGLE_CLIENT_ID=
CSS_GOOGLE_CLIENT_SECRET=

# OAuth - GitHub
CSS_GITHUB_CLIENT_ID=
CSS_GITHUB_CLIENT_SECRET=

# OAuth - Facebook
CSS_FACEBOOK_CLIENT_ID=
CSS_FACEBOOK_CLIENT_SECRET=

# OAuth - WeChat
CSS_WECHAT_CLIENT_ID=
CSS_WECHAT_CLIENT_SECRET=
# qrconnect | oauth2
CSS_WECHAT_MODE=qrconnect
EOF
    chmod 600 "$ENV_FILE"
  else
    say "Env exists, keeping: $ENV_FILE"
  fi
}

write_server(){
  say "Writing web/server.cjs ..."
  cat >"$WEB_DIR/server.cjs" <<'EOF'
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
EOF
}

write_frontend(){
  say "Writing public files..."
  cat >"$PUB_DIR/app.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"/>
  <title>CSS Studio</title>
  <link rel="stylesheet" href="/static/styles.css"/>
</head>
<body>
  <div id="bg"></div>

  <header id="topbar" class="topbar hidden">
    <div class="left">
      <button id="langBtn" class="pill">EN</button>
    </div>
    <div class="center">
      <div class="brand">C S S&nbsp;&nbsp;S T U D I O</div>
    </div>
    <div class="right">
      <button id="userBtn" class="pill user">Login ▾</button>
      <div id="menu" class="menu hidden"></div>
    </div>
  </header>

  <main id="main">
    <section class="hero">
      <button id="logoBtn" class="logoWrap" aria-label="CSS">
        <div id="disc" class="disc">
          <div class="discInner"></div>
          <div class="logoText">
            <div class="logoMain" id="logoMain">CSS</div>
            <div class="logoSub" id="logoSub">STUDIO</div>
          </div>
        </div>
        <div class="tagline" id="tagline">Say “CSS”, witness the miracle.</div>
      </button>
    </section>

    <section id="panelHost" class="panelHost hidden"></section>
  </main>

  <div id="modal" class="modal hidden">
    <div class="modalCard">
      <div class="modalHeader">
        <div id="modalTitle">Modal</div>
        <button id="modalClose" class="iconBtn">✕</button>
      </div>
      <div id="modalBody" class="modalBody"></div>
    </div>
  </div>

  <script src="/static/app.js"></script>
</body>
</html>
EOF

  cat >"$PUB_DIR/styles.css" <<'EOF'
:root{
  --accent:#00ff3a;
  --fg:#e9f3ee;
  --muted:#a6b7ae;
  --shadow: 0 18px 60px rgba(0,0,0,.55);
  --radius:14px;
  --disc-vw: 20vw; /* desktop: 1/5 */
  --aura: 18;
  --ring-stroke: 9;
  --ring-glow: 18;
}
@media (max-width: 680px){ :root{ --disc-vw: 33vw; } } /* mobile: 1/3 */

*{ box-sizing:border-box; }
html,body{ height:100%; margin:0; font-family: ui-sans-serif, system-ui, -apple-system, Segoe UI, Roboto, Helvetica, Arial; color:var(--fg); background:#000; }
#bg{
  position:fixed; inset:0;
  background:
    radial-gradient(600px 600px at 50% 50%, rgba(0,255,58,.22), transparent 60%),
    radial-gradient(1200px 1200px at 50% 50%, rgba(0,255,58,.12), rgba(0,0,0,.85) 60%),
    radial-gradient(1600px 1200px at 50% 60%, rgba(0,0,0,.35), rgba(0,0,0,.94));
  filter:saturate(1.05) contrast(1.02);
  z-index:-1;
}

.topbar{
  position:fixed; top:0; left:0; right:0;
  height:64px; display:flex; align-items:center; justify-content:space-between;
  padding: 0 16px;
  backdrop-filter: blur(10px);
  background: linear-gradient(to bottom, rgba(0,0,0,.62), rgba(0,0,0,.18));
  border-bottom: 1px solid rgba(255,255,255,.06);
  z-index:50;
  transition: opacity .22s ease, transform .22s ease;
}
.topbar.hidden{ opacity:0; transform: translateY(-10px); pointer-events:none; }

.pill{
  padding: 10px 14px;
  border-radius: 999px;
  border: 1px solid rgba(255,255,255,.10);
  background: rgba(0,0,0,.25);
  color: var(--fg);
  cursor:pointer;
  box-shadow: 0 10px 26px rgba(0,0,0,.25);
}
.pill:hover{ border-color: rgba(255,255,255,.20); }

.brand{ font-size: 13px; letter-spacing: .40em; opacity:.72; user-select:none; }

main{ min-height:100vh; display:flex; align-items:center; justify-content:center; padding-top:64px; }
.hero{ display:flex; flex-direction:column; align-items:center; justify-content:center; padding: 24px; }
.logoWrap{ border:0; background:transparent; color:inherit; cursor:pointer; text-align:center; }

.disc{
  width: var(--disc-vw);
  aspect-ratio: 1/1;
  border-radius: 999px;
  position:relative;
  margin: 0 auto;
  filter: drop-shadow(0 30px 80px rgba(0,255,58,.12));
}
.discInner{
  position:absolute; inset:0;
  border-radius:999px;
  background:
    radial-gradient(circle at 50% 45%, rgba(0,255,58,.34), rgba(0,0,0,.78) 55%),
    radial-gradient(circle at 55% 60%, rgba(0,255,58,.18), transparent 52%);
  box-shadow:
    inset 0 0 0 1px rgba(255,255,255,.06),
    0 0 0 calc(var(--aura) * 1px) rgba(0,255,58,.11),
    0 0 0 calc((var(--aura) + 18) * 1px) rgba(0,255,58,.07);
  animation: breathe 2.8s ease-in-out infinite;
  transform-origin:center;
}
.logoText{ position:absolute; inset:0; display:flex; flex-direction:column; align-items:center; justify-content:center; }
.logoMain{ font-size: clamp(44px, 5vw, 74px); font-weight: 800; letter-spacing:.16em; text-shadow: 0 10px 40px rgba(0,0,0,.65); }
.logoSub{ margin-top: 10px; font-size: 14px; letter-spacing: .48em; opacity:.65; }
.tagline{ margin-top: 18px; font-size: 14px; opacity:.72; }
@keyframes breathe{ 0%{transform:scale(1)} 50%{transform:scale(1.03)} 100%{transform:scale(1)} }

/* audio reactive */
.disc.audio .discInner{ animation:none; transition: transform .08s linear, box-shadow .08s linear; }

/* menu */
.menu{
  position:absolute; top: 56px; right: 16px; width: 340px;
  background: rgba(10,12,11,.72);
  border: 1px solid rgba(255,255,255,.08);
  border-radius: var(--radius);
  box-shadow: var(--shadow);
  padding: 10px;
  backdrop-filter: blur(16px);
}
.menu.hidden{ display:none; }
.menuItem{ display:flex; align-items:center; justify-content:space-between; padding: 10px 10px; border-radius: 10px; cursor:pointer; color: var(--fg); }
.menuItem:hover{ background: rgba(255,255,255,.06); }
.menuLeft{ display:flex; gap:10px; align-items:center; }
.badge{ font-size:12px; opacity:.7; }
.sep{ height:1px; background: rgba(255,255,255,.07); margin: 8px 0; }

/* panels */
.panelHost{
  position: fixed; right: 18px; top: 84px;
  width: 520px; max-height: calc(100vh - 110px); overflow:auto;
  background: rgba(10,12,11,.72);
  border: 1px solid rgba(255,255,255,.08);
  border-radius: var(--radius);
  box-shadow: var(--shadow);
  padding: 14px;
  backdrop-filter: blur(16px);
}
@media (max-width: 680px){
  .panelHost{ right: 12px; left: 12px; width:auto; }
}
.panelHost.hidden{ display:none; }
.panelTitle{ font-weight: 700; letter-spacing:.06em; }
.panelSub{ margin-top:6px; color: var(--muted); font-size: 13px; }

.field{ margin-top: 12px; }
label{ display:block; font-size:12px; color:var(--muted); margin-bottom:6px; }
input, textarea{
  width:100%; padding: 10px 12px;
  border-radius: 12px;
  border: 1px solid rgba(255,255,255,.10);
  background: rgba(0,0,0,.25);
  color: var(--fg);
}
textarea{ min-height: 120px; resize: vertical; }
.row{ display:flex; gap:10px; }
.row > *{ flex:1; }
.btn{
  display:inline-flex; align-items:center; justify-content:center;
  padding: 10px 12px;
  border-radius: 12px;
  border: 1px solid rgba(255,255,255,.10);
  background: rgba(255,255,255,.06);
  color: var(--fg);
  cursor:pointer;
}
.btn:hover{ background: rgba(255,255,255,.10); }
.mini{ font-size:12px; opacity:.8; }

/* media stage (Listen/Watch) */
.mediaStage{
  margin-top: 12px;
  border-radius: 16px;
  overflow:hidden;
  border: 1px solid rgba(255,255,255,.08);
  background: rgba(0,0,0,.22);
}
.mediaStage .bg{
  position: relative;
  height: 260px;
  background-size: cover;
  background-position: center;
}
@media (max-width: 680px){ .mediaStage .bg{ height: 220px; } }
.mediaStage .bg::after{
  content:"";
  position:absolute; inset:0;
  background: radial-gradient(600px 300px at 50% 65%, rgba(0,0,0,.18), rgba(0,0,0,.78));
}
.mediaStage .center{
  position:absolute; inset:0;
  display:flex; align-items:center; justify-content:center;
}
.reelWrap{
  width: 180px; aspect-ratio: 1/1;
  position:relative;
  filter: drop-shadow(0 30px 80px rgba(0,255,58,.12));
}
.reel{
  position:absolute; inset:0;
  border-radius: 999px;
  background:
    radial-gradient(circle at 50% 45%, rgba(0,255,58,.28), rgba(0,0,0,.82) 58%),
    radial-gradient(circle at 58% 62%, rgba(0,255,58,.16), transparent 55%);
  box-shadow:
    inset 0 0 0 1px rgba(255,255,255,.06),
    0 0 0 calc(var(--aura) * 1px) rgba(0,255,58,.10),
    0 0 0 calc((var(--aura) + 18) * 1px) rgba(0,255,58,.06);
  transform-origin:center;
}
.reel.rotating{ animation: spin 2.6s linear infinite; }
@keyframes spin{ to{ transform: rotate(360deg); } }

.reelLabel{
  position:absolute; inset:0;
  display:flex; align-items:center; justify-content:center;
  font-weight:800;
  letter-spacing:.20em;
  opacity:.9;
  text-shadow: 0 14px 44px rgba(0,0,0,.75);
}
.reelLabel span{ font-size: 26px; }
.ringSvg{
  position:absolute; inset:-10px;
  width: calc(100% + 20px);
  height: calc(100% + 20px);
  pointer-events:none;
  filter: drop-shadow(0 0 calc(var(--ring-glow) * 1px) rgba(0,255,58,.25));
}
.ringSvg circle{
  fill: none;
  stroke: rgba(0,255,58,.95);
  stroke-width: calc(var(--ring-stroke) * 1px);
  stroke-linecap: round;
  opacity: .92;
}
.ringSvg .track{
  stroke: rgba(255,255,255,.08);
  opacity: 1;
}

.controls{
  padding: 12px;
  display:flex;
  flex-direction:column;
  gap:10px;
}
EOF

  cat >"$PUB_DIR/app.js" <<'EOF'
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
EOF
}

write_node_pkg(){
  say "Writing package.json and installing deps..."
  cat >"$WEB_DIR/package.json" <<'EOF'
{
  "name": "cssstudio",
  "version": "1.0.0",
  "private": true,
  "main": "server.cjs",
  "scripts": { "start": "node server.cjs" },
  "dependencies": { "cookie-parser": "^1.4.6", "express": "^4.19.2" }
}
EOF
  (cd "$WEB_DIR" && npm install --omit=dev >/dev/null)
}

write_systemd(){
  say "Writing systemd: $SVC_FILE (cssstudio.service)..."
  cat >"$SVC_FILE" <<EOF
[Unit]
Description=CSS Studio
After=network.target

[Service]
Type=simple
WorkingDirectory=$WEB_DIR
EnvironmentFile=$ENV_FILE
ExecStart=/usr/bin/node $WEB_DIR/server.cjs
Restart=always
RestartSec=2
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable cssstudio.service >/dev/null || true
}

write_nginx_https_only(){
  say "Writing nginx (HTTPS only) for cssstudio.app ..."
  if [ ! -f "$FULLCHAIN" ] || [ ! -f "$PRIVKEY" ]; then
    say "ERROR: TLS cert not found at:"
    say "  $FULLCHAIN"
    say "  $PRIVKEY"
    say "Run certbot first, then re-run this script."
    exit 1
  fi

  cat >"$NGX_AVAIL" <<EOF
server {
  listen 80;
  server_name cssstudio.app www.cssstudio.app;
  return 301 https://cssstudio.app\$request_uri;
}

server {
  listen 443 ssl http2;
  server_name cssstudio.app;

  ssl_certificate     $FULLCHAIN;
  ssl_certificate_key $PRIVKEY;

  add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
  add_header X-Content-Type-Options nosniff always;
  add_header X-Frame-Options DENY always;
  add_header Referrer-Policy no-referrer always;

  location / {
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;

    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;

    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
  }
}

server {
  listen 443 ssl http2;
  server_name www.cssstudio.app;
  ssl_certificate     $FULLCHAIN;
  ssl_certificate_key $PRIVKEY;
  return 301 https://cssstudio.app\$request_uri;
}
EOF

  ln -sf "$NGX_AVAIL" "$NGX_ENABLED"
  nginx -t >/dev/null
  systemctl reload nginx || systemctl restart nginx
}

start_services(){
  say "Starting cssstudio.service ..."
  systemctl restart cssstudio.service
  systemctl status cssstudio.service --no-pager -n 30 || true
}

verify(){
  say "Verify local..."
  curl -sS http://127.0.0.1:3000/api/health | head -c 200; echo
  say "Verify public (HTTPS)..."
  curl -sS https://cssstudio.app/api/health | head -c 200 || true; echo
}

main(){
  need_root
  install_pkgs
  ensure_dirs
  write_env
  write_server
  write_frontend
  write_node_pkg
  write_systemd
  write_nginx_https_only
  start_services
  verify

  say "DONE."
  say "Next steps:"
  say "1) Edit env: sudo nano $ENV_FILE"
  say "2) Ensure CSS_BASE_URL=https://cssstudio.app and all OAuth secrets are set."
  say "Open: https://cssstudio.app/app"
}

main "$@"