#!/usr/bin/env bash
set -euo pipefail

# CSS Studio — Plan A Full Rebuild (single script = ONLY source of truth)
# + Lyric Builder panel (京典十节圣诗 / extensible templates)
# - Select template -> auto-generate 10-part structure -> one-click Copy / Export (TXT/JSON)
# - Future-ready: Suno API wiring slot (UI stub + backend stub endpoint)
#
# Usage:
#   sudo bash ./cssstudio_script.sh
#
# Env file:
#   /etc/cssstudio/cssstudio.env (required; script will create template if missing)

APP_ROOT="/var/www/cssstudio"
WEB_DIR="$APP_ROOT/web"
PUB_DIR="$APP_ROOT/public"
DATA_DIR="$APP_ROOT/data"
ENV_DIR="/etc/cssstudio"
ENV_FILE="$ENV_DIR/cssstudio.env"
SVC_NAME="cssstudio-auth"
SVC_FILE="/etc/systemd/system/${SVC_NAME}.service"
NGINX_AVAIL="/etc/nginx/sites-available/cssstudio.app.conf"
NGINX_ENABLED="/etc/nginx/sites-enabled/cssstudio.app.conf"

say(){ printf "\n\033[1;32m[cssstudio]\033[0m %s\n" "$*"; }
die(){ printf "\n\033[1;31m[cssstudio:ERR]\033[0m %s\n" "$*" >&2; exit 1; }

need_root(){ [ "${EUID:-$(id -u)}" -eq 0 ] || die "Please run as root: sudo bash ./cssstudio_script.sh"; }
ensure_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

make_dirs(){
  say "Creating directories..."
  mkdir -p "$WEB_DIR" "$PUB_DIR" "$DATA_DIR" "$ENV_DIR"
  chown -R www-data:www-data "$APP_ROOT" || true
}

write_env_template(){
  if [ ! -f "$ENV_FILE" ]; then
    say "Creating env template: $ENV_FILE"
    cat >"$ENV_FILE" <<'EOF'
# CSS Studio env (source of truth)

# REQUIRED: your public base URL (must match your domain + https)
CSS_BASE_URL=https://cssstudio.app

# REQUIRED: session secret (change to a long random string)
CSS_SESSION_SECRET=change-me-please

# OAuth: Google
CSS_GOOGLE_CLIENT_ID=
CSS_GOOGLE_CLIENT_SECRET=

# OAuth: GitHub
CSS_GITHUB_CLIENT_ID=
CSS_GITHUB_CLIENT_SECRET=

# OAuth: Facebook
CSS_FACEBOOK_CLIENT_ID=
CSS_FACEBOOK_CLIENT_SECRET=

# OAuth: WeChat (Open Platform)
CSS_WECHAT_CLIENT_ID=
CSS_WECHAT_CLIENT_SECRET=
# qrconnect (PC扫码) or oauth2 (公众号/H5)
CSS_WECHAT_MODE=qrconnect

# Optional
PORT=3000
NODE_ENV=production

# Future: Suno API (optional)
# CSS_SUNO_API_KEY=
# CSS_SUNO_ENDPOINT=
EOF
    chmod 600 "$ENV_FILE"
  fi
}

install_deps(){
  say "Installing dependencies (node + npm packages)..."
  ensure_cmd node
  ensure_cmd npm
  mkdir -p "$WEB_DIR"
  cat >"$WEB_DIR/package.json" <<'EOF'
{
  "name": "cssstudio-web",
  "private": true,
  "type": "commonjs",
  "main": "server.cjs",
  "dependencies": {
    "express": "^4.19.2",
    "cookie-parser": "^1.4.6",
    "better-sqlite3": "^9.6.0"
  }
}
EOF
  (cd "$WEB_DIR" && npm install --omit=dev)
}

write_server(){
  say "Writing backend: $WEB_DIR/server.cjs"
  cat >"$WEB_DIR/server.cjs" <<'EOF'
"use strict";

const path = require("path");
const crypto = require("crypto");
const express = require("express");
const cookieParser = require("cookie-parser");
const Database = require("better-sqlite3");

const APP_ROOT = "/var/www/cssstudio";
const PUB_DIR = path.join(APP_ROOT, "public");
const DATA_DIR = path.join(APP_ROOT, "data");
const DB_PATH = path.join(DATA_DIR, "cssstudio.sqlite");

const PORT = process.env.PORT ? Number(process.env.PORT) : 3000;
const BASE_URL = (process.env.CSS_BASE_URL || "").trim();
const SESSION_SECRET = (process.env.CSS_SESSION_SECRET || "").trim();
const NODE_ENV = (process.env.NODE_ENV || "production").trim();

function mustEnv() {
  if (!BASE_URL) throw new Error("Missing env CSS_BASE_URL (e.g. https://cssstudio.app)");
  if (!SESSION_SECRET || SESSION_SECRET === "change-me" || SESSION_SECRET.includes("change-me")) {
    throw new Error("Missing/weak env CSS_SESSION_SECRET");
  }
}
mustEnv();

const app = express();
app.disable("x-powered-by");
app.use(cookieParser());
app.use(express.json({ limit: "1mb" }));

// --------- Extensible registries (single source here) ---------
const SOCIAL_PROVIDERS = [
  { id: "google",   label: "Google",   start: "/api/auth/google" },
  { id: "github",   label: "GitHub",   start: "/api/auth/github" },
  { id: "facebook", label: "Facebook", start: "/api/auth/facebook" },
  { id: "wechat",   label: "WeChat",   start: "/api/auth/wechat" }
];

const LYRIC_TEMPLATES = [
  {
    id: "jingdian10",
    name: "京典十节圣诗 (JingDian 10)",
    description: "Verse1, Verse2, Chorus1, Verse3, Verse4, Chorus2, Bridge, Chorus3, Chorus4, Outro",
    schema: {
      parts: ["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"],
      maxChars: 5000
    }
  }
];

// ---------- DB ----------
const db = new Database(DB_PATH);
db.pragma("journal_mode = WAL");
db.exec(`
CREATE TABLE IF NOT EXISTS users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  provider TEXT NOT NULL,
  provider_id TEXT NOT NULL,
  email TEXT,
  name TEXT,
  avatar_url TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  UNIQUE(provider, provider_id)
);
CREATE TABLE IF NOT EXISTS sessions (
  token TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS settings (
  user_id INTEGER PRIMARY KEY,
  json TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS subscriptions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  email TEXT NOT NULL,
  plan TEXT NOT NULL,
  source TEXT NOT NULL,
  user_id INTEGER,
  ip TEXT,
  ua TEXT,
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS feedback (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  message TEXT NOT NULL,
  email TEXT,
  page TEXT,
  user_id INTEGER,
  ip TEXT,
  ua TEXT,
  created_at INTEGER NOT NULL
);
`);

const stmtGetSession = db.prepare("SELECT token,user_id,expires_at FROM sessions WHERE token=?");
const stmtDelSession = db.prepare("DELETE FROM sessions WHERE token=?");
const stmtInsSession = db.prepare("INSERT INTO sessions(token,user_id,created_at,expires_at) VALUES(?,?,?,?)");

const stmtUpsertUser = db.prepare(`
INSERT INTO users(provider, provider_id, email, name, avatar_url, created_at, updated_at)
VALUES(@provider,@provider_id,@email,@name,@avatar_url,@now,@now)
ON CONFLICT(provider, provider_id) DO UPDATE SET
  email=excluded.email,
  name=excluded.name,
  avatar_url=excluded.avatar_url,
  updated_at=excluded.updated_at
RETURNING id, provider, provider_id, email, name, avatar_url;
`);
const stmtGetUserById = db.prepare("SELECT id,provider,provider_id,email,name,avatar_url FROM users WHERE id=?");

const DEFAULT_SETTINGS = {
  uiLanguage: "en",
  site: {
    brandName: "CSS Studio",
    tagline: "Say “CSS”, witness the miracle.",
    wakeWord: "CSS",
    logoMainText: "CSS",
    logoSubText: "STUDIO",
    accentColor: "#00ff3a"
  },
  visuals: {
    discSize: 360,
    aura: 18,
    breathSeconds: 2.8,
    swirl: 0.18,
    drift: 0.12,
    bgPreset: "green_mystic"
  },
  customDomain: { enabled: false, domain: "", dnsTxtToken: "", verifiedAt: 0 },

  integrations: {
    socialProviders: ["google","github","facebook","wechat"],
    lyricTemplates: ["jingdian10"]
  }
};

const stmtGetSettings = db.prepare("SELECT json FROM settings WHERE user_id=?");
const stmtUpsertSettings = db.prepare(`
INSERT INTO settings(user_id,json,updated_at) VALUES(?,?,?)
ON CONFLICT(user_id) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at
`);

function nowMs(){ return Date.now(); }
function randHex(n=24){ return crypto.randomBytes(n).toString("hex"); }
function hmac(s){ return crypto.createHmac("sha256", SESSION_SECRET).update(s).digest("hex"); }

function cookieOpts(){
  const https = BASE_URL.startsWith("https://");
  return { httpOnly:true, secure: https || NODE_ENV === "production", sameSite:"Lax", path:"/" };
}
function setCookie(res, name, value, maxAgeSec){
  res.cookie(name, value, { ...cookieOpts(), maxAge: maxAgeSec * 1000 });
}
function clearCookie(res, name){
  res.cookie(name, "", { ...cookieOpts(), maxAge: 0 });
}
function getSessionToken(req){
  return (req.cookies && req.cookies.css_session) ? String(req.cookies.css_session) : "";
}
function getAuthedUser(req){
  const token = getSessionToken(req);
  if (!token) return null;
  const row = stmtGetSession.get(token);
  if (!row) return null;
  if (row.expires_at < nowMs()) { try{ stmtDelSession.run(token); }catch{} return null; }
  return stmtGetUserById.get(row.user_id) || null;
}
function createSession(res, userId){
  const token = randHex(24) + "." + hmac(randHex(12)).slice(0, 16);
  const created = nowMs();
  const expires = created + 1000 * 60 * 60 * 24 * 14;
  stmtInsSession.run(token, userId, created, expires);
  setCookie(res, "css_session", token, 60 * 60 * 24 * 14);
  return token;
}
function destroySession(req, res){
  const token = getSessionToken(req);
  if (token) { try{ stmtDelSession.run(token); }catch{} }
  clearCookie(res, "css_session");
  clearCookie(res, "css_g_state");
  clearCookie(res, "css_gh_state");
  clearCookie(res, "css_fb_state");
  clearCookie(res, "css_wx_state");
}

function mergeDeep(a, b){
  const out = Array.isArray(a) ? [...a] : (a && typeof a === "object" ? { ...a } : a);
  if (!b || typeof b !== "object") return out;
  for (const k of Object.keys(b)) {
    const bv = b[k];
    const av = out && typeof out === "object" ? out[k] : undefined;
    if (bv && typeof bv === "object" && !Array.isArray(bv) && av && typeof av === "object" && !Array.isArray(av)) {
      out[k] = mergeDeep(av, bv);
    } else {
      out[k] = bv;
    }
  }
  return out;
}

function getEffectiveSettings(userId){
  if (!userId) return DEFAULT_SETTINGS;
  const row = stmtGetSettings.get(userId);
  if (!row || !row.json) return DEFAULT_SETTINGS;
  try{
    const saved = JSON.parse(row.json);
    return mergeDeep(DEFAULT_SETTINGS, saved);
  }catch{
    return DEFAULT_SETTINGS;
  }
}

function requireAuth(req, res, next){
  const u = getAuthedUser(req);
  if (!u) return res.status(401).json({ ok:false, error:"NOT_LOGGED_IN" });
  req.user = u;
  next();
}

function urljoin(a,b){
  return String(a).replace(/\/+$/,"") + "/" + String(b).replace(/^\/+/,"");
}
function stateCookieName(provider){
  if (provider === "google") return "css_g_state";
  if (provider === "github") return "css_gh_state";
  if (provider === "facebook") return "css_fb_state";
  if (provider === "wechat") return "css_wx_state";
  return "css_state";
}
function makeState(){ return randHex(24); }

async function fetchJson(url, opts){
  const r = await fetch(url, opts);
  const t = await r.text();
  let j;
  try{ j = JSON.parse(t); }catch{
    const e = new Error(`Non-JSON from ${url}: ${t.slice(0,200)}`);
    e.status = r.status;
    throw e;
  }
  if (!r.ok) {
    const e = new Error(`HTTP ${r.status} from ${url}: ${t.slice(0,300)}`);
    e.status = r.status;
    e.body = j;
    throw e;
  }
  return j;
}

async function exchangeGoogle(code){
  const client_id = (process.env.CSS_GOOGLE_CLIENT_ID || "").trim();
  const client_secret = (process.env.CSS_GOOGLE_CLIENT_SECRET || "").trim();
  if (!client_id || !client_secret) throw new Error("Google env missing (CSS_GOOGLE_CLIENT_ID/SECRET)");
  const redirect_uri = urljoin(BASE_URL, "/oauth/google/callback");
  const body = new URLSearchParams({ code, client_id, client_secret, redirect_uri, grant_type:"authorization_code" });
  const tok = await fetchJson("https://oauth2.googleapis.com/token", {
    method:"POST",
    headers:{ "Content-Type":"application/x-www-form-urlencoded" },
    body
  });
  const access_token = tok.access_token;
  if (!access_token) throw new Error("Google token missing access_token");
  const user = await fetchJson("https://openidconnect.googleapis.com/v1/userinfo", {
    headers:{ "Authorization": `Bearer ${access_token}` }
  });
  return {
    provider:"google",
    provider_id: String(user.sub || user.id || ""),
    email: String(user.email || ""),
    name: String(user.name || user.given_name || ""),
    avatar_url: String(user.picture || "")
  };
}

async function exchangeGitHub(code){
  const client_id = (process.env.CSS_GITHUB_CLIENT_ID || "").trim();
  const client_secret = (process.env.CSS_GITHUB_CLIENT_SECRET || "").trim();
  if (!client_id || !client_secret) throw new Error("GitHub env missing (CSS_GITHUB_CLIENT_ID/SECRET)");
  const redirect_uri = urljoin(BASE_URL, "/oauth/github/callback");
  const body = new URLSearchParams({ client_id, client_secret, code, redirect_uri });
  const tokRes = await fetch("https://github.com/login/oauth/access_token", {
    method:"POST",
    headers:{ "Accept":"application/json", "Content-Type":"application/x-www-form-urlencoded" },
    body
  });
  const tokText = await tokRes.text();
  let tokJson; try{ tokJson = JSON.parse(tokText); }catch{ throw new Error("GitHub token non-JSON"); }
  if (!tokRes.ok) throw new Error(`GitHub token HTTP ${tokRes.status}`);
  const access_token = tokJson.access_token;
  if (!access_token) throw new Error("GitHub token missing access_token");

  const user = await fetchJson("https://api.github.com/user", {
    headers:{ "Authorization": `Bearer ${access_token}`, "User-Agent":"cssstudio" }
  });

  let email = user.email ? String(user.email) : "";
  if (!email) {
    try{
      const emails = await fetchJson("https://api.github.com/user/emails", {
        headers:{ "Authorization": `Bearer ${access_token}`, "User-Agent":"cssstudio" }
      });
      const primary = Array.isArray(emails) ? emails.find(e=>e && e.primary) : null;
      const verified = Array.isArray(emails) ? emails.find(e=>e && e.verified) : null;
      email = (primary && primary.email) ? String(primary.email) : (verified && verified.email) ? String(verified.email) : "";
    }catch{}
  }

  return {
    provider:"github",
    provider_id: String(user.id || ""),
    email,
    name: String(user.name || user.login || ""),
    avatar_url: String(user.avatar_url || "")
  };
}

async function exchangeFacebook(code){
  const client_id = (process.env.CSS_FACEBOOK_CLIENT_ID || "").trim();
  const client_secret = (process.env.CSS_FACEBOOK_CLIENT_SECRET || "").trim();
  if (!client_id || !client_secret) throw new Error("Facebook env missing (CSS_FACEBOOK_CLIENT_ID/SECRET)");
  const redirect_uri = urljoin(BASE_URL, "/oauth/facebook/callback");

  const tokUrl = new URL("https://graph.facebook.com/v20.0/oauth/access_token");
  tokUrl.searchParams.set("client_id", client_id);
  tokUrl.searchParams.set("client_secret", client_secret);
  tokUrl.searchParams.set("redirect_uri", redirect_uri);
  tokUrl.searchParams.set("code", code);
  const tok = await fetchJson(tokUrl.toString(), { method:"GET" });

  const access_token = tok.access_token;
  if (!access_token) throw new Error("Facebook token missing access_token");

  const meUrl = new URL("https://graph.facebook.com/me");
  meUrl.searchParams.set("fields", "id,name,email,picture");
  meUrl.searchParams.set("access_token", access_token);
  const me = await fetchJson(meUrl.toString(), { method:"GET" });

  const avatar = me.picture && me.picture.data && me.picture.data.url ? String(me.picture.data.url) : "";
  return {
    provider:"facebook",
    provider_id: String(me.id || ""),
    email: String(me.email || ""),
    name: String(me.name || ""),
    avatar_url: avatar
  };
}

async function exchangeWeChat(code){
  const appid = (process.env.CSS_WECHAT_CLIENT_ID || "").trim();
  const secret = (process.env.CSS_WECHAT_CLIENT_SECRET || "").trim();
  if (!appid || !secret) throw new Error("WeChat env missing (CSS_WECHAT_CLIENT_ID/SECRET)");
  const tokUrl = new URL("https://api.weixin.qq.com/sns/oauth2/access_token");
  tokUrl.searchParams.set("appid", appid);
  tokUrl.searchParams.set("secret", secret);
  tokUrl.searchParams.set("code", code);
  tokUrl.searchParams.set("grant_type", "authorization_code");
  const tok = await fetchJson(tokUrl.toString(), { method:"GET" });

  const access_token = tok.access_token;
  const openid = tok.openid;
  if (!access_token || !openid) throw new Error("WeChat token missing access_token/openid");

  const meUrl = new URL("https://api.weixin.qq.com/sns/userinfo");
  meUrl.searchParams.set("access_token", access_token);
  meUrl.searchParams.set("openid", openid);
  meUrl.searchParams.set("lang", "zh_CN");
  const me = await fetchJson(meUrl.toString(), { method:"GET" });

  const avatar = me.headimgurl ? String(me.headimgurl) : "";
  return {
    provider:"wechat",
    provider_id: String(me.unionid || me.openid || openid),
    email: "",
    name: String(me.nickname || "WeChat User"),
    avatar_url: avatar
  };
}

function upsertAndSession(res, profile){
  const now = nowMs();
  const row = stmtUpsertUser.get({ ...profile, now });
  createSession(res, row.id);
  return { id: row.id, email: row.email || "", name: row.name || "", avatar_url: row.avatar_url || "" };
}

function callbackOkRedirect(){ return urljoin(BASE_URL, "/app?logged_in=1"); }
function callbackErrRedirect(msg){
  const u = new URL(urljoin(BASE_URL, "/app"));
  u.searchParams.set("auth_error", String(msg || "auth_failed").slice(0,180));
  return u.toString();
}

// ---------- Routes ----------
app.get("/api/health", (req,res)=>res.json({ ok:true, ts: nowMs() }));

app.get("/api/me", (req,res)=>{
  const u = getAuthedUser(req);
  const settings = getEffectiveSettings(u ? u.id : null);
  res.json({
    ok:true,
    loggedIn: !!u,
    user: u ? { id:u.id, email:u.email||"", name:u.name||"", avatar_url:u.avatar_url||"", provider:u.provider } : null,
    settings,
    registries: {
      socialProviders: SOCIAL_PROVIDERS,
      lyricTemplates: LYRIC_TEMPLATES
    }
  });
});

app.post("/api/logout", (req,res)=>{ destroySession(req,res); res.json({ ok:true }); });
app.get("/api/logout",  (req,res)=>{ destroySession(req,res); res.json({ ok:true }); });

app.get("/api/settings", requireAuth, (req,res)=>{
  res.json({ ok:true, settings: getEffectiveSettings(req.user.id) });
});
app.post("/api/settings", requireAuth, (req,res)=>{
  const patch = req.body && typeof req.body === "object" ? req.body : {};
  const merged = mergeDeep(getEffectiveSettings(req.user.id), patch);
  stmtUpsertSettings.run(req.user.id, JSON.stringify(merged), nowMs());
  res.json({ ok:true, settings: merged });
});

// Subscription module
app.post("/api/subscribe", (req,res)=>{
  const body = req.body && typeof req.body === "object" ? req.body : {};
  const email = String(body.email || "").trim().toLowerCase();
  const plan = String(body.plan || "updates").trim();
  const source = String(body.source || "web").trim();
  if (!email || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return res.status(400).json({ ok:false, error:"INVALID_EMAIL" });
  const u = getAuthedUser(req);
  const ip = (req.headers["x-forwarded-for"] ? String(req.headers["x-forwarded-for"]).split(",")[0] : req.socket.remoteAddress) || "";
  const ua = String(req.headers["user-agent"] || "");
  db.prepare("INSERT INTO subscriptions(email,plan,source,user_id,ip,ua,created_at) VALUES(?,?,?,?,?,?,?)")
    .run(email, plan, source, u ? u.id : null, ip, ua, nowMs());
  res.json({ ok:true });
});

// Feedback module
app.post("/api/feedback", (req,res)=>{
  const body = req.body && typeof req.body === "object" ? req.body : {};
  const message = String(body.message || "").trim();
  const email = String(body.email || "").trim();
  const page = String(body.page || "").trim();
  if (!message || message.length < 3) return res.status(400).json({ ok:false, error:"EMPTY_MESSAGE" });
  const u = getAuthedUser(req);
  const ip = (req.headers["x-forwarded-for"] ? String(req.headers["x-forwarded-for"]).split(",")[0] : req.socket.remoteAddress) || "";
  const ua = String(req.headers["user-agent"] || "");
  db.prepare("INSERT INTO feedback(message,email,page,user_id,ip,ua,created_at) VALUES(?,?,?,?,?,?,?)")
    .run(message.slice(0,2000), email.slice(0,200), page.slice(0,200), u ? u.id : null, ip, ua, nowMs());
  res.json({ ok:true });
});

// Future-ready: Suno creation stub (disabled unless env configured)
app.post("/api/suno/create", (req,res)=>{
  const key = (process.env.CSS_SUNO_API_KEY || "").trim();
  const endpoint = (process.env.CSS_SUNO_ENDPOINT || "").trim();
  if (!key || !endpoint) return res.status(501).json({ ok:false, error:"SUNO_NOT_CONFIGURED" });
  // Keep stub only. Implement later by editing ONLY mother script.
  return res.status(501).json({ ok:false, error:"SUNO_STUB_NOT_IMPLEMENTED" });
});

// Debug env summaries
app.get("/api/debug/oauth_env", (req,res)=>{
  res.json({
    ok:true,
    baseUrl: BASE_URL || "",
    google:   { hasId: !!process.env.CSS_GOOGLE_CLIENT_ID,   hasSecret: !!process.env.CSS_GOOGLE_CLIENT_SECRET },
    github:   { hasId: !!process.env.CSS_GITHUB_CLIENT_ID,   hasSecret: !!process.env.CSS_GITHUB_CLIENT_SECRET },
    facebook: { hasId: !!process.env.CSS_FACEBOOK_CLIENT_ID, hasSecret: !!process.env.CSS_FACEBOOK_CLIENT_SECRET },
    wechat:   { hasId: !!process.env.CSS_WECHAT_CLIENT_ID,   hasSecret: !!process.env.CSS_WECHAT_CLIENT_SECRET, mode: String(process.env.CSS_WECHAT_MODE || "qrconnect") },
    suno:     { hasKey: !!process.env.CSS_SUNO_API_KEY, hasEndpoint: !!process.env.CSS_SUNO_ENDPOINT }
  });
});

// ---------- OAuth start ----------
app.get("/api/auth/google", (req,res)=>{
  const client_id = (process.env.CSS_GOOGLE_CLIENT_ID || "").trim();
  if (!client_id) return res.status(500).send("Google not configured");
  const state = makeState();
  setCookie(res, stateCookieName("google"), state, 600);

  const redirect_uri = urljoin(BASE_URL, "/oauth/google/callback");
  const u = new URL("https://accounts.google.com/o/oauth2/v2/auth");
  u.searchParams.set("client_id", client_id);
  u.searchParams.set("redirect_uri", redirect_uri);
  u.searchParams.set("response_type", "code");
  u.searchParams.set("scope", "openid email profile");
  u.searchParams.set("state", state);
  u.searchParams.set("prompt", "select_account");
  res.redirect(302, u.toString());
});

app.get("/api/auth/github", (req,res)=>{
  const client_id = (process.env.CSS_GITHUB_CLIENT_ID || "").trim();
  if (!client_id) return res.status(500).send("GitHub not configured");
  const state = makeState();
  setCookie(res, stateCookieName("github"), state, 600);

  const redirect_uri = urljoin(BASE_URL, "/oauth/github/callback");
  const u = new URL("https://github.com/login/oauth/authorize");
  u.searchParams.set("client_id", client_id);
  u.searchParams.set("redirect_uri", redirect_uri);
  u.searchParams.set("scope", "read:user user:email");
  u.searchParams.set("state", state);
  res.redirect(302, u.toString());
});

app.get("/api/auth/facebook", (req,res)=>{
  const client_id = (process.env.CSS_FACEBOOK_CLIENT_ID || "").trim();
  if (!client_id) return res.status(500).send("Facebook not configured");
  const state = makeState();
  setCookie(res, stateCookieName("facebook"), state, 600);

  const redirect_uri = urljoin(BASE_URL, "/oauth/facebook/callback");
  const u = new URL("https://www.facebook.com/v20.0/dialog/oauth");
  u.searchParams.set("client_id", client_id);
  u.searchParams.set("redirect_uri", redirect_uri);
  u.searchParams.set("state", state);
  u.searchParams.set("scope", "public_profile,email");
  res.redirect(302, u.toString());
});

app.get("/api/auth/wechat", (req,res)=>{
  const appid = (process.env.CSS_WECHAT_CLIENT_ID || "").trim();
  if (!appid) return res.status(500).send("WeChat not configured");
  const mode = String(process.env.CSS_WECHAT_MODE || "qrconnect").trim().toLowerCase();
  const state = makeState();
  setCookie(res, stateCookieName("wechat"), state, 600);

  const redirect_uri = encodeURIComponent(urljoin(BASE_URL, "/oauth/wechat/callback"));
  if (mode === "oauth2") {
    const u = `https://open.weixin.qq.com/connect/oauth2/authorize?appid=${encodeURIComponent(appid)}&redirect_uri=${redirect_uri}&response_type=code&scope=snsapi_userinfo&state=${encodeURIComponent(state)}#wechat_redirect`;
    return res.redirect(302, u);
  }
  const u = `https://open.weixin.qq.com/connect/qrconnect?appid=${encodeURIComponent(appid)}&redirect_uri=${redirect_uri}&response_type=code&scope=snsapi_login&state=${encodeURIComponent(state)}#wechat_redirect`;
  return res.redirect(302, u);
});

// ---------- OAuth callbacks ----------
app.get("/oauth/google/callback", async (req,res)=>{
  try{
    const { code, state, error } = req.query || {};
    if (error) return res.redirect(302, callbackErrRedirect(error));
    if (!code || !state) return res.redirect(302, callbackErrRedirect("missing_code_or_state"));
    const expected = req.cookies[stateCookieName("google")] || "";
    if (!expected || String(state) !== String(expected)) return res.redirect(302, callbackErrRedirect("bad_state"));
    clearCookie(res, stateCookieName("google"));
    const profile = await exchangeGoogle(String(code));
    if (!profile.provider_id) throw new Error("google profile missing id");
    upsertAndSession(res, profile);
    res.redirect(302, callbackOkRedirect());
  }catch(e){
    res.redirect(302, callbackErrRedirect(e && e.message ? e.message : "google_callback_failed"));
  }
});

app.get("/oauth/github/callback", async (req,res)=>{
  try{
    const { code, state, error } = req.query || {};
    if (error) return res.redirect(302, callbackErrRedirect(error));
    if (!code || !state) return res.redirect(302, callbackErrRedirect("missing_code_or_state"));
    const expected = req.cookies[stateCookieName("github")] || "";
    if (!expected || String(state) !== String(expected)) return res.redirect(302, callbackErrRedirect("bad_state"));
    clearCookie(res, stateCookieName("github"));
    const profile = await exchangeGitHub(String(code));
    if (!profile.provider_id) throw new Error("github profile missing id");
    upsertAndSession(res, profile);
    res.redirect(302, callbackOkRedirect());
  }catch(e){
    res.redirect(302, callbackErrRedirect(e && e.message ? e.message : "github_callback_failed"));
  }
});

app.get("/oauth/facebook/callback", async (req,res)=>{
  try{
    const { code, state, error } = req.query || {};
    if (error) return res.redirect(302, callbackErrRedirect(error));
    if (!code || !state) return res.redirect(302, callbackErrRedirect("missing_code_or_state"));
    const expected = req.cookies[stateCookieName("facebook")] || "";
    if (!expected || String(state) !== String(expected)) return res.redirect(302, callbackErrRedirect("bad_state"));
    clearCookie(res, stateCookieName("facebook"));
    const profile = await exchangeFacebook(String(code));
    if (!profile.provider_id) throw new Error("facebook profile missing id");
    upsertAndSession(res, profile);
    res.redirect(302, callbackOkRedirect());
  }catch(e){
    res.redirect(302, callbackErrRedirect(e && e.message ? e.message : "facebook_callback_failed"));
  }
});

app.get("/oauth/wechat/callback", async (req,res)=>{
  try{
    const { code, state, error } = req.query || {};
    if (error) return res.redirect(302, callbackErrRedirect(error));
    if (!code || !state) return res.redirect(302, callbackErrRedirect("missing_code_or_state"));
    const expected = req.cookies[stateCookieName("wechat")] || "";
    if (!expected || String(state) !== String(expected)) return res.redirect(302, callbackErrRedirect("bad_state"));
    clearCookie(res, stateCookieName("wechat"));
    const profile = await exchangeWeChat(String(code));
    if (!profile.provider_id) throw new Error("wechat profile missing id");
    upsertAndSession(res, profile);
    res.redirect(302, callbackOkRedirect());
  }catch(e){
    res.redirect(302, callbackErrRedirect(e && e.message ? e.message : "wechat_callback_failed"));
  }
});

// ---------- Static + App shell ----------
app.use(express.static(PUB_DIR, { maxAge: "1h", etag: true }));
app.get(["/","/app"], (req,res)=>res.sendFile(path.join(PUB_DIR, "index.html")));

app.listen(PORT, "127.0.0.1", ()=>{
  console.log(`[cssstudio] listening on http://127.0.0.1:${PORT}`);
});
EOF
}

write_public(){
  say "Writing frontend: $PUB_DIR/index.html + ui.js + app.js + styles.css"

  cat >"$PUB_DIR/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>CSS Studio</title>
  <link rel="stylesheet" href="/styles.css" />
</head>
<body>
  <div class="topbar-hit" id="topbarHit"></div>

  <div class="topbar" id="topbar">
    <div class="topbar-left">
      <div class="dd left" id="langDD">
        <div class="pill" id="langBtn" title="Language">
          <span class="ico">🌐</span>
          <span class="label" id="langLabel">EN</span>
          <svg class="chev" viewBox="0 0 24 24" fill="none"><path d="M6 9l6 6 6-6" stroke="currentColor" stroke-width="2"/></svg>
        </div>
        <div class="dd-panel" id="langPanel"></div>
      </div>
    </div>

    <div class="topbar-center">
      <div class="site-title" id="siteTitle">CSS STUDIO</div>
    </div>

    <div class="topbar-right">
      <div class="dd right" id="userDD">
        <div class="pill login" id="userBtn">
          <span class="badge" id="userBadge">⌁</span>
          <span class="label" id="userLabel">Login</span>
          <svg class="chev" viewBox="0 0 24 24" fill="none"><path d="M6 9l6 6 6-6" stroke="currentColor" stroke-width="2"/></svg>
        </div>

        <div class="dd-panel" id="userPanel">
          <!-- Login providers (shown only when logged out + enabled in Integrations panel) -->
          <div class="dd-item" id="loginGoogle"><span class="ico">🟦</span><div class="dd-text"><div class="dd-title">Google</div><div class="dd-sub">OAuth</div></div></div>
          <div class="dd-item" id="loginGithub"><span class="ico">⬛️</span><div class="dd-text"><div class="dd-title">GitHub</div><div class="dd-sub">OAuth</div></div></div>
          <div class="dd-item" id="loginFacebook"><span class="ico">🟦</span><div class="dd-text"><div class="dd-title">Facebook</div><div class="dd-sub">OAuth</div></div></div>
          <div class="dd-item" id="loginWeChat"><span class="ico">🟩</span><div class="dd-text"><div class="dd-title">WeChat</div><div class="dd-sub">QR / OAuth</div></div></div>

          <div class="dd-sep"></div>

          <!-- Panels -->
          <div class="dd-item" id="openLyricBuilder"><span class="ico">🎼</span><div class="dd-text"><div class="dd-title" id="txtLyricBuilder">Lyric Builder</div><div class="dd-sub" id="txtLyricBuilderSub">JingDian 10 & more</div></div></div>
          <div class="dd-item" id="openSettings"><span class="ico">⚙️</span><div class="dd-text"><div class="dd-title" id="txtSettings">Settings</div><div class="dd-sub" id="txtSettingsSub">Your UI parameters</div></div></div>
          <div class="dd-item" id="openIntegrations"><span class="ico">🧩</span><div class="dd-text"><div class="dd-title" id="txtIntegrations">Integrations</div><div class="dd-sub" id="txtIntegrationsSub">Providers & templates</div></div></div>
          <div class="dd-item" id="openSubscribe"><span class="ico">✉️</span><div class="dd-text"><div class="dd-title" id="txtSubscribe">Subscribe</div><div class="dd-sub" id="txtSubscribeSub">Get updates</div></div></div>
          <div class="dd-item" id="openFeedback"><span class="ico">🗯️</span><div class="dd-text"><div class="dd-title" id="txtFeedback">Feedback</div><div class="dd-sub" id="txtFeedbackSub">Tell us anything</div></div></div>

          <div class="dd-sep"></div>

          <div class="dd-item" id="logoutBtn"><span class="ico">↩︎</span><div class="dd-text"><div class="dd-title" id="txtLogout">Logout</div><div class="dd-sub" id="txtLogoutSub">Clear session</div></div></div>
        </div>
      </div>
    </div>
  </div>

  <main class="stage">
    <div class="brand">
      <div class="ring" id="ring">
        <div class="ring-halo" id="ringHalo"></div>
        <div class="logo" id="logo">
          <div class="main" id="logoMain">CSS</div>
          <div class="sub" id="logoSub">STUDIO</div>
        </div>
      </div>
      <div class="tagline" id="tagline">Say “CSS”, witness the miracle.</div>
    </div>
  </main>

  <!-- Modal -->
  <div class="modal" id="modal">
    <div class="modal-card">
      <div class="modal-title" id="modalTitle">Panel</div>
      <div class="modal-body" id="modalBody"></div>
      <div class="modal-actions">
        <button class="btn" id="modalClose">Close</button>
        <button class="btn primary" id="modalSave">Save</button>
      </div>
    </div>
  </div>

  <script src="/ui.js"></script>
  <script src="/app.js"></script>
</body>
</html>
EOF

  cat >"$PUB_DIR/ui.js" <<'EOF'
"use strict";

/**
 * i18n architecture:
 * - Full language list (Google-translate-like selection)
 * - UI strings currently implemented for en/zh; other languages fallback to English
 * - Future: add more keys per language here, mother script regenerates site
 */

const I18N = {
  en: {
    login: "Login",
    lyricBuilder: "Lyric Builder",
    lyricBuilderSub: "JingDian 10 & more",
    settings: "Settings",
    settingsSub: "Your UI parameters",
    integrations: "Integrations",
    integrationsSub: "Providers & templates",
    subscribe: "Subscribe",
    subscribeSub: "Get updates",
    feedback: "Feedback",
    feedbackSub: "Tell us anything",
    logout: "Logout",
    logoutSub: "Clear session",

    panelSettingsTitle: "Settings (Saved per user)",
    panelSubscribeTitle: "Subscribe",
    panelFeedbackTitle: "Feedback",
    panelIntegrationsTitle: "Integrations",
    panelLyricTitle: "Lyric Builder",
    needLogin: "You must login to save settings.",
    saveOk: "Saved.",
    sendOk: "Sent. Thank you!",
    err: "Error",
    email: "Email",
    plan: "Plan",
    message: "Message",
    page: "Page",
    optional: "optional",
    language: "Language",
    moreLanguages: "More languages",
    searchLanguage: "Search language…",
    close: "Close",

    tabSocial: "Social Providers",
    tabLyric: "Lyric Templates",
    tabFuture: "Future Slots",
    enabled: "Enabled",
    notConfigured: "Not configured (env missing)",
    lyricSelected: "Selected templates",
    socialShown: "Shown login providers",

    // Lyric builder
    template: "Template",
    songTitle: "Song Title",
    style: "Style",
    hintStyle: "Music style keywords (future: sent to Suno)",
    generate: "Generate",
    copy: "Copy",
    exportTxt: "Export TXT",
    exportJson: "Export JSON",
    placeholderLine: "Write here…",
    generated: "Generated.",
    copied: "Copied to clipboard.",
    exportDone: "Exported.",
    sunoFuture: "Suno API (future)",
    sunoNotConfigured: "Suno not configured on server.",
    sunoStub: "This is a future slot. We'll wire it later by editing ONLY the mother script."
  },
  zh: {
    login: "登录",
    lyricBuilder: "歌词工坊",
    lyricBuilderSub: "京典十节 & 更多",
    settings: "设置",
    settingsSub: "你的UI参数",
    integrations: "接口扩展",
    integrationsSub: "平台与模板",
    subscribe: "订阅",
    subscribeSub: "接收更新",
    feedback: "反馈",
    feedbackSub: "告诉我们任何事",
    logout: "退出",
    logoutSub: "清除会话",

    panelSettingsTitle: "设置（按用户保存）",
    panelSubscribeTitle: "订阅",
    panelFeedbackTitle: "反馈",
    panelIntegrationsTitle: "接口扩展",
    panelLyricTitle: "歌词工坊",
    needLogin: "需要登录后才能保存设置。",
    saveOk: "已保存。",
    sendOk: "已发送，谢谢！",
    err: "错误",
    email: "邮箱",
    plan: "方案",
    message: "内容",
    page: "页面",
    optional: "可选",
    language: "语言",
    moreLanguages: "更多语言",
    searchLanguage: "搜索语言…",
    close: "关闭",

    tabSocial: "社交平台",
    tabLyric: "歌词模板",
    tabFuture: "预留扩展位",
    enabled: "启用",
    notConfigured: "未配置（env缺失）",
    lyricSelected: "已选模板",
    socialShown: "显示的登录平台",

    // Lyric builder
    template: "模板",
    songTitle: "歌曲标题",
    style: "音乐风格",
    hintStyle: "风格关键词（未来：可直接送入 Suno）",
    generate: "生成结构",
    copy: "一键复制",
    exportTxt: "导出 TXT",
    exportJson: "导出 JSON",
    placeholderLine: "在这里写…",
    generated: "已生成。",
    copied: "已复制到剪贴板。",
    exportDone: "已导出。",
    sunoFuture: "Suno API（未来）",
    sunoNotConfigured: "服务器尚未配置 Suno。",
    sunoStub: "这是未来接口位：之后只改母脚本即可接入。"
  }
};

// Full language catalog (100+). Top10 shown in dropdown; "More" opens full search.
const LANGUAGES = [
  // Top popular 10
  { code:"en", name:"English", top:true },
  { code:"zh", name:"中文", top:true },
  { code:"es", name:"Español", top:true },
  { code:"fr", name:"Français", top:true },
  { code:"de", name:"Deutsch", top:true },
  { code:"ja", name:"日本語", top:true },
  { code:"ko", name:"한국어", top:true },
  { code:"pt", name:"Português", top:true },
  { code:"ru", name:"Русский", top:true },
  { code:"ar", name:"العربية", top:true },

  // Extended list (selection support)
  { code:"af", name:"Afrikaans" },
  { code:"sq", name:"Shqip" },
  { code:"am", name:"አማርኛ" },
  { code:"hy", name:"Հայերեն" },
  { code:"az", name:"Azərbaycan" },
  { code:"eu", name:"Euskara" },
  { code:"be", name:"Беларуская" },
  { code:"bn", name:"বাংলা" },
  { code:"bs", name:"Bosanski" },
  { code:"bg", name:"Български" },
  { code:"ca", name:"Català" },
  { code:"ceb", name:"Cebuano" },
  { code:"ny", name:"Chichewa" },
  { code:"co", name:"Corsu" },
  { code:"hr", name:"Hrvatski" },
  { code:"cs", name:"Čeština" },
  { code:"da", name:"Dansk" },
  { code:"nl", name:"Nederlands" },
  { code:"eo", name:"Esperanto" },
  { code:"et", name:"Eesti" },
  { code:"tl", name:"Filipino" },
  { code:"fi", name:"Suomi" },
  { code:"fy", name:"Frysk" },
  { code:"gl", name:"Galego" },
  { code:"ka", name:"ქართული" },
  { code:"el", name:"Ελληνικά" },
  { code:"gu", name:"ગુજરાતી" },
  { code:"ht", name:"Kreyòl ayisyen" },
  { code:"ha", name:"Hausa" },
  { code:"haw", name:"ʻŌlelo Hawaiʻi" },
  { code:"he", name:"עברית" },
  { code:"hi", name:"हिन्दी" },
  { code:"hmn", name:"Hmong" },
  { code:"hu", name:"Magyar" },
  { code:"is", name:"Íslenska" },
  { code:"ig", name:"Igbo" },
  { code:"id", name:"Bahasa Indonesia" },
  { code:"ga", name:"Gaeilge" },
  { code:"it", name:"Italiano" },
  { code:"jv", name:"Basa Jawa" },
  { code:"kn", name:"ಕನ್ನಡ" },
  { code:"kk", name:"Қазақ" },
  { code:"km", name:"ខ្មែរ" },
  { code:"rw", name:"Kinyarwanda" },
  { code:"ku", name:"Kurdî" },
  { code:"ky", name:"Кыргызча" },
  { code:"lo", name:"ລາວ" },
  { code:"la", name:"Latina" },
  { code:"lv", name:"Latviešu" },
  { code:"lt", name:"Lietuvių" },
  { code:"lb", name:"Lëtzebuergesch" },
  { code:"mk", name:"Македонски" },
  { code:"mg", name:"Malagasy" },
  { code:"ms", name:"Bahasa Melayu" },
  { code:"ml", name:"മലയാളം" },
  { code:"mt", name:"Malti" },
  { code:"mi", name:"Māori" },
  { code:"mr", name:"मराठी" },
  { code:"mn", name:"Монгол" },
  { code:"my", name:"မြန်မာ" },
  { code:"ne", name:"नेपाली" },
  { code:"no", name:"Norsk" },
  { code:"or", name:"ଓଡ଼ିଆ" },
  { code:"ps", name:"پښتو" },
  { code:"fa", name:"فارسی" },
  { code:"pl", name:"Polski" },
  { code:"pa", name:"ਪੰਜਾਬੀ" },
  { code:"ro", name:"Română" },
  { code:"sm", name:"Gagana Samoa" },
  { code:"gd", name:"Gàidhlig" },
  { code:"sr", name:"Српски" },
  { code:"st", name:"Sesotho" },
  { code:"sn", name:"Shona" },
  { code:"sd", name:"سنڌي" },
  { code:"si", name:"සිංහල" },
  { code:"sk", name:"Slovenčina" },
  { code:"sl", name:"Slovenščina" },
  { code:"so", name:"Soomaali" },
  { code:"su", name:"Basa Sunda" },
  { code:"sw", name:"Kiswahili" },
  { code:"sv", name:"Svenska" },
  { code:"tg", name:"Тоҷикӣ" },
  { code:"ta", name:"தமிழ்" },
  { code:"tt", name:"Татар" },
  { code:"te", name:"తెలుగు" },
  { code:"th", name:"ไทย" },
  { code:"tr", name:"Türkçe" },
  { code:"tk", name:"Türkmen" },
  { code:"uk", name:"Українська" },
  { code:"ur", name:"اردو" },
  { code:"ug", name:"ئۇيغۇرچە" },
  { code:"uz", name:"O‘zbek" },
  { code:"vi", name:"Tiếng Việt" },
  { code:"cy", name:"Cymraeg" },
  { code:"xh", name:"isiXhosa" },
  { code:"yi", name:"ייִדיש" },
  { code:"yo", name:"Yorùbá" },
  { code:"zu", name:"isiZulu" }
];

function t(lang, key){
  const L = I18N[lang] || I18N.en;
  return L[key] || I18N.en[key] || key;
}

function langName(code){
  const x = LANGUAGES.find(l=>l.code===code);
  return x ? x.name : code;
}
EOF

  cat >"$PUB_DIR/app.js" <<'EOF'
"use strict";

let ME = null;
let LANG = "en";

const $ = (s)=>document.querySelector(s);

function openDD(dd){ dd.classList.add("open"); }
function closeDD(dd){ dd.classList.remove("open"); }
function toggleDD(dd){ dd.classList.toggle("open"); }

function showMenuOnTopHover(){
  const hit = $("#topbarHit");
  const body = document.body;
  let timer = null;
  hit.addEventListener("mouseenter", ()=>{
    body.classList.add("menu-visible");
    if (timer) clearTimeout(timer);
  });
  hit.addEventListener("mouseleave", ()=>{
    timer = setTimeout(()=>body.classList.remove("menu-visible"), 400);
  });
}

function escapeHtml(s){
  return String(s||"").replace(/[&<>"']/g, c=>({ "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;" }[c]));
}

async function api(path, opts){
  const r = await fetch(path, { credentials:"include", ...opts });
  const txt = await r.text();
  let j=null;
  try{ j = JSON.parse(txt); }catch{ throw new Error(txt || `HTTP ${r.status}`); }
  if (!r.ok || !j.ok) throw new Error(j.error || `HTTP ${r.status}`);
  return j;
}

function detectInitialLang(){
  const ls = localStorage.getItem("cssstudio_lang");
  if (ls) return ls;

  const nav = (navigator.language || "en").toLowerCase();
  if (nav.startsWith("zh")) return "zh";
  if (nav.startsWith("en")) return "en";

  const short = nav.split("-")[0];
  const exists = (typeof LANGUAGES !== "undefined") && LANGUAGES.some(l=>l.code===short);
  return exists ? short : "en";
}

function setLang(code){
  LANG = code || "en";
  localStorage.setItem("cssstudio_lang", LANG);
  $("#langLabel").textContent = LANG.toUpperCase();

  $("#txtLyricBuilder").textContent = t(LANG,"lyricBuilder");
  $("#txtLyricBuilderSub").textContent = t(LANG,"lyricBuilderSub");
  $("#txtSettings").textContent = t(LANG,"settings");
  $("#txtSettingsSub").textContent = t(LANG,"settingsSub");
  $("#txtIntegrations").textContent = t(LANG,"integrations");
  $("#txtIntegrationsSub").textContent = t(LANG,"integrationsSub");
  $("#txtSubscribe").textContent = t(LANG,"subscribe");
  $("#txtSubscribeSub").textContent = t(LANG,"subscribeSub");
  $("#txtFeedback").textContent = t(LANG,"feedback");
  $("#txtFeedbackSub").textContent = t(LANG,"feedbackSub");
  $("#txtLogout").textContent = t(LANG,"logout");
  $("#txtLogoutSub").textContent = t(LANG,"logoutSub");
}

function buildLangDropdown(){
  const panel = $("#langPanel");
  const top10 = LANGUAGES.filter(l=>l.top);
  panel.innerHTML = [
    ...top10.map(l=>`
      <div class="dd-item" data-lang="${escapeHtml(l.code)}">
        <div class="flag">🌐</div>
        <div class="dd-text"><div class="dd-title">${escapeHtml(l.name)}</div><div class="dd-sub">${escapeHtml(l.code.toUpperCase())}</div></div>
        <div class="dd-code">${escapeHtml(l.code.toUpperCase())}</div>
      </div>
    `),
    `<div class="dd-sep"></div>`,
    `<div class="dd-item" id="moreLangsBtn">
      <div class="flag">＋</div>
      <div class="dd-text"><div class="dd-title">${escapeHtml(t(LANG,"moreLanguages"))}</div><div class="dd-sub">${escapeHtml(t(LANG,"searchLanguage"))}</div></div>
    </div>`
  ].join("");
}

function applySettings(settings, loggedIn){
  const r = document.documentElement;
  const v = settings.visuals || {};
  const s = settings.site || {};

  r.style.setProperty("--ring-size", `${Number(v.discSize||360)}px`);
  r.style.setProperty("--breath-seconds", `${Number(v.breathSeconds||2.8)}s`);

  const aura = Math.max(6, Math.min(30, Number(v.aura||18)));
  $("#ringHalo").style.inset = `-${aura}%`;

  if (s.accentColor) r.style.setProperty("--accent", s.accentColor);

  $("#logoMain").textContent = s.logoMainText || "CSS";
  $("#logoSub").textContent = s.logoSubText || "STUDIO";
  $("#tagline").textContent = s.tagline || "";

  const title = $("#siteTitle");
  title.textContent = (s.brandName || "CSS Studio").toUpperCase();
  title.classList.toggle("bright", !!loggedIn);

  const isMobile = window.matchMedia("(max-width: 768px)").matches;
  if (isMobile && loggedIn) title.style.display = "none";
  else title.style.display = "block";

  title.style.transform = isMobile ? "scale(0.92)" : "scale(1)";
  const sec = Number(v.breathSeconds||2.8);
  title.style.setProperty("--title-breath", `${sec}s`);
}

function renderProvidersVisibility(){
  const integ = (ME && ME.settings && ME.settings.integrations) ? ME.settings.integrations : {};
  const enabled = Array.isArray(integ.socialProviders) ? integ.socialProviders : ["google","github","facebook","wechat"];

  const logged = !!(ME && ME.loggedIn);
  const show = (id)=> enabled.includes(id) && !logged;

  $("#loginGoogle").style.display   = show("google")   ? "flex" : "none";
  $("#loginGithub").style.display   = show("github")   ? "flex" : "none";
  $("#loginFacebook").style.display = show("facebook") ? "flex" : "none";
  $("#loginWeChat").style.display   = show("wechat")   ? "flex" : "none";

  $("#logoutBtn").style.display = logged ? "flex" : "none";
}

function renderUser(){
  const logged = !!(ME && ME.loggedIn);
  const u = ME && ME.user ? ME.user : null;

  $("#userLabel").textContent = logged ? (u.name || u.email || "User") : t(LANG,"login");
  $("#userBadge").textContent = logged ? "●" : "⌁";

  applySettings(ME.settings, logged);
  renderProvidersVisibility();
}

function openModal(title, bodyHtml, showSave){
  $("#modalTitle").textContent = title;
  $("#modalBody").innerHTML = bodyHtml;
  $("#modal").classList.add("show");
  $("#modalSave").style.display = showSave ? "inline-flex" : "none";
}
function closeModal(){ $("#modal").classList.remove("show"); }

function panelSettings(){
  const s = (ME && ME.settings) ? ME.settings : {};
  const site = s.site || {};
  const v = s.visuals || {};

  const body = `
    <div class="grid">
      <label>${escapeHtml(t(LANG,"language"))}</label>
      <div class="lang-inline">
        <div class="lang-pill">${escapeHtml(langName(LANG))} <span class="muted">(${escapeHtml(LANG.toUpperCase())})</span></div>
        <button class="btn" id="btnPickLang">${escapeHtml(t(LANG,"moreLanguages"))}</button>
      </div>

      <label>Brand Name</label><input id="f_brandName" value="${escapeHtml(site.brandName||"")}" />
      <label>Tagline</label><input id="f_tagline" value="${escapeHtml(site.tagline||"")}" />
      <label>Logo Main</label><input id="f_logoMain" value="${escapeHtml(site.logoMainText||"")}" />
      <label>Logo Sub</label><input id="f_logoSub" value="${escapeHtml(site.logoSubText||"")}" />
      <label>Accent Color</label><input id="f_accent" value="${escapeHtml(site.accentColor||"")}" placeholder="#00ff3a" />

      <div class="sep"></div>

      <label>Disc Size</label><input id="f_disc" type="number" value="${Number(v.discSize||360)}" />
      <label>Aura (%)</label><input id="f_aura" type="number" value="${Number(v.aura||18)}" />
      <label>Breath Seconds</label><input id="f_breath" type="number" step="0.1" value="${Number(v.breathSeconds||2.8)}" />
    </div>
    <div class="hint">${escapeHtml(t(LANG,"needLogin"))}</div>
  `;
  openModal(t(LANG,"panelSettingsTitle"), body, true);

  $("#btnPickLang").addEventListener("click", ()=>{
    openLanguagePicker();
  });
}

function panelSubscribe(){
  const body = `
    <div class="grid">
      <label>${escapeHtml(t(LANG,"email"))}</label><input id="sub_email" placeholder="you@example.com" />
      <label>${escapeHtml(t(LANG,"plan"))}</label>
      <select id="sub_plan">
        <option value="updates">updates</option>
        <option value="beta">beta</option>
        <option value="pro">pro</option>
      </select>
    </div>
    <div class="hint">${escapeHtml(t(LANG,"subscribeSub"))}</div>
  `;
  openModal(t(LANG,"panelSubscribeTitle"), body, true);
}

function panelFeedback(){
  const body = `
    <div class="grid">
      <label>${escapeHtml(t(LANG,"email"))} (${escapeHtml(t(LANG,"optional"))})</label><input id="fb_email" placeholder="you@example.com" />
      <label>${escapeHtml(t(LANG,"page"))} (${escapeHtml(t(LANG,"optional"))})</label><input id="fb_page" value="${escapeHtml(location.pathname)}" />
      <label>${escapeHtml(t(LANG,"message"))}</label><textarea id="fb_msg" rows="6" placeholder="Tell us anything..."></textarea>
    </div>
  `;
  openModal(t(LANG,"panelFeedbackTitle"), body, true);
}

function panelIntegrations(){
  const settings = (ME && ME.settings) ? ME.settings : {};
  const integ = settings.integrations || {};
  const enabledProviders = Array.isArray(integ.socialProviders) ? integ.socialProviders : ["google","github","facebook","wechat"];
  const enabledTemplates = Array.isArray(integ.lyricTemplates) ? integ.lyricTemplates : ["jingdian10"];

  const reg = (ME && ME.registries) ? ME.registries : { socialProviders:[], lyricTemplates:[] };
  const providers = reg.socialProviders || [];
  const templates = reg.lyricTemplates || [];

  const provRows = providers.map(p=>{
    const checked = enabledProviders.includes(p.id) ? "checked" : "";
    return `
      <div class="row">
        <div class="row-left">
          <div class="row-title">${escapeHtml(p.label)}</div>
          <div class="row-sub">${escapeHtml(t(LANG,"enabled"))}</div>
        </div>
        <label class="switch">
          <input type="checkbox" data-prov="${escapeHtml(p.id)}" ${checked}>
          <span class="slider"></span>
        </label>
      </div>
    `;
  }).join("");

  const tmplRows = templates.map(tpl=>{
    const checked = enabledTemplates.includes(tpl.id) ? "checked" : "";
    return `
      <div class="row">
        <div class="row-left">
          <div class="row-title">${escapeHtml(tpl.name)}</div>
          <div class="row-sub">${escapeHtml(tpl.description || "")}</div>
        </div>
        <label class="switch">
          <input type="checkbox" data-tpl="${escapeHtml(tpl.id)}" ${checked}>
          <span class="slider"></span>
        </label>
      </div>
    `;
  }).join("");

  const body = `
    <div class="tabs">
      <button class="tab active" data-tab="social">${escapeHtml(t(LANG,"tabSocial"))}</button>
      <button class="tab" data-tab="lyric">${escapeHtml(t(LANG,"tabLyric"))}</button>
      <button class="tab" data-tab="future">${escapeHtml(t(LANG,"tabFuture"))}</button>
    </div>

    <div class="tabpane show" id="tab_social">
      <div class="subnote">${escapeHtml(t(LANG,"socialShown"))}</div>
      ${provRows || `<div class="hint">No providers registry.</div>`}
    </div>

    <div class="tabpane" id="tab_lyric">
      <div class="subnote">${escapeHtml(t(LANG,"lyricSelected"))}</div>
      ${tmplRows || `<div class="hint">No templates registry.</div>`}
      <div class="hint" style="margin-top:12px;">Future: add more templates & generators by editing ONLY the mother script (server registry).</div>
    </div>

    <div class="tabpane" id="tab_future">
      <div class="hint">Reserved: more panels/slots for future interfaces (more social platforms, more lyric structures, more generators, plugins).</div>
    </div>

    <div class="hint">${escapeHtml(t(LANG,"needLogin"))}</div>
  `;
  openModal(t(LANG,"panelIntegrationsTitle"), body, true);

  document.querySelectorAll(".tab").forEach(btn=>{
    btn.addEventListener("click", ()=>{
      document.querySelectorAll(".tab").forEach(b=>b.classList.remove("active"));
      btn.classList.add("active");
      const tab = btn.getAttribute("data-tab");
      document.querySelectorAll(".tabpane").forEach(p=>p.classList.remove("show"));
      $("#tab_"+tab).classList.add("show");
    });
  });
}

// ---------- Lyric Builder ----------
function getEnabledTemplateIds(){
  const integ = (ME && ME.settings && ME.settings.integrations) ? ME.settings.integrations : {};
  return Array.isArray(integ.lyricTemplates) ? integ.lyricTemplates : ["jingdian10"];
}
function getTemplates(){
  const reg = (ME && ME.registries) ? ME.registries : null;
  const all = reg && Array.isArray(reg.lyricTemplates) ? reg.lyricTemplates : [];
  const enabledIds = getEnabledTemplateIds();
  const enabled = all.filter(t=>enabledIds.includes(t.id));
  return enabled.length ? enabled : all;
}
function currentTemplateById(id){
  return getTemplates().find(t=>t.id===id) || getTemplates()[0] || null;
}

function buildLyricTextFromEditor(){
  const title = ($("#ly_title")?.value || "").trim();
  const style = ($("#ly_style")?.value || "").trim();
  const tplId = ($("#ly_tpl")?.value || "").trim();
  const tpl = currentTemplateById(tplId);
  const parts = tpl?.schema?.parts || [];
  let out = "";
  if (title) out += `# ${title}\n\n`;
  if (style) out += `Style: ${style}\n\n`;
  parts.forEach((p, i)=>{
    const ta = document.querySelector(`textarea[data-part="${i}"]`);
    const content = (ta?.value || "").trim();
    out += `${p}:\n${content}\n\n`;
  });
  return out.trim() + "\n";
}

function buildLyricJsonFromEditor(){
  const title = ($("#ly_title")?.value || "").trim();
  const style = ($("#ly_style")?.value || "").trim();
  const tplId = ($("#ly_tpl")?.value || "").trim();
  const tpl = currentTemplateById(tplId);
  const parts = tpl?.schema?.parts || [];
  const sections = parts.map((p, i)=>{
    const ta = document.querySelector(`textarea[data-part="${i}"]`);
    return { name: p, text: (ta?.value || "").trim() };
  });
  return {
    title,
    style,
    templateId: tplId,
    templateName: tpl?.name || "",
    structure: parts,
    sections,
    future: {
      suno: {
        title,
        style,
        lyrics: sections.map(s=>`[${s.name}]\n${s.text}`).join("\n\n")
      }
    }
  };
}

function downloadFile(filename, text, mime){
  const blob = new Blob([text], { type: mime || "text/plain" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(()=>URL.revokeObjectURL(url), 800);
}

async function copyToClipboard(text){
  try{
    await navigator.clipboard.writeText(text);
    return true;
  }catch{
    // fallback
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position="fixed";
    ta.style.left="-9999px";
    document.body.appendChild(ta);
    ta.select();
    const ok = document.execCommand("copy");
    ta.remove();
    return ok;
  }
}

function panelLyricBuilder(){
  const templates = getTemplates();
  const firstId = templates[0]?.id || "jingdian10";
  const options = templates.map(tpl=>`<option value="${escapeHtml(tpl.id)}">${escapeHtml(tpl.name)}</option>`).join("");

  const body = `
    <div class="lyric-panel">
      <div class="lyric-head grid2">
        <div>
          <label>${escapeHtml(t(LANG,"template"))}</label>
          <select id="ly_tpl">${options}</select>
        </div>
        <div>
          <label>${escapeHtml(t(LANG,"songTitle"))}</label>
          <input id="ly_title" placeholder="e.g. Fate Trial · Final War" />
        </div>
        <div class="span2">
          <label>${escapeHtml(t(LANG,"style"))}</label>
          <input id="ly_style" placeholder="${escapeHtml(t(LANG,"hintStyle"))}" />
        </div>

        <div class="span2 ly-actions">
          <button class="btn primary" id="ly_generate">${escapeHtml(t(LANG,"generate"))}</button>
          <button class="btn" id="ly_copy">${escapeHtml(t(LANG,"copy"))}</button>
          <button class="btn" id="ly_txt">${escapeHtml(t(LANG,"exportTxt"))}</button>
          <button class="btn" id="ly_json">${escapeHtml(t(LANG,"exportJson"))}</button>
        </div>
      </div>

      <div class="lyric-editor" id="ly_editor"></div>

      <div class="lyric-foot">
        <div class="hint">
          <div class="h-title">${escapeHtml(t(LANG,"sunoFuture"))}</div>
          <div class="h-sub">${escapeHtml(t(LANG,"sunoStub"))}</div>
        </div>
      </div>
    </div>
  `;
  openModal(t(LANG,"panelLyricTitle"), body, false);

  // initialize selection
  $("#ly_tpl").value = firstId;
  renderLyricEditor(firstId);

  $("#ly_tpl").addEventListener("change", ()=>{
    renderLyricEditor($("#ly_tpl").value);
  });

  $("#ly_generate").addEventListener("click", ()=>{
    renderLyricEditor($("#ly_tpl").value, true);
    toast(t(LANG,"generated"));
  });

  $("#ly_copy").addEventListener("click", async ()=>{
    const text = buildLyricTextFromEditor();
    const ok = await copyToClipboard(text);
    toast(ok ? t(LANG,"copied") : `${t(LANG,"err")}: copy failed`);
  });

  $("#ly_txt").addEventListener("click", ()=>{
    const title = ($("#ly_title").value || "cssstudio_lyrics").trim().replace(/[^\w\-]+/g,"_").slice(0,50) || "cssstudio_lyrics";
    downloadFile(`${title}.txt`, buildLyricTextFromEditor(), "text/plain");
    toast(t(LANG,"exportDone"));
  });

  $("#ly_json").addEventListener("click", ()=>{
    const title = ($("#ly_title").value || "cssstudio_lyrics").trim().replace(/[^\w\-]+/g,"_").slice(0,50) || "cssstudio_lyrics";
    const j = buildLyricJsonFromEditor();
    downloadFile(`${title}.json`, JSON.stringify(j, null, 2), "application/json");
    toast(t(LANG,"exportDone"));
  });
}

function renderLyricEditor(tplId, forceReset){
  const tpl = currentTemplateById(tplId);
  const parts = tpl?.schema?.parts || [];
  const ed = $("#ly_editor");

  // preserve existing content unless forceReset
  const old = [];
  if (!forceReset) {
    document.querySelectorAll("textarea[data-part]").forEach(ta=>{
      old[Number(ta.getAttribute("data-part"))] = ta.value || "";
    });
  }

  ed.innerHTML = parts.map((p, i)=>{
    const val = escapeHtml((old[i] || "").trim());
    const placeholder = escapeHtml(t(LANG,"placeholderLine"));
    return `
      <div class="ly-block">
        <div class="ly-title">${escapeHtml(p)}</div>
        <textarea data-part="${i}" rows="5" placeholder="${placeholder}">${val}</textarea>
      </div>
    `;
  }).join("");
}

// ---------- Language picker (All languages + search) ----------
function openLanguagePicker(){
  const listHtml = LANGUAGES
    .map(l=>`<div class="lang-item" data-lang="${escapeHtml(l.code)}">
      <div class="lang-name">${escapeHtml(l.name)}</div>
      <div class="lang-code">${escapeHtml(l.code.toUpperCase())}</div>
    </div>`).join("");

  const body = `
    <div class="lang-picker">
      <div class="lang-search">
        <input id="langSearch" placeholder="${escapeHtml(t(LANG,"searchLanguage"))}" />
      </div>
      <div class="lang-list" id="langList">${listHtml}</div>
    </div>
  `;
  openModal(t(LANG,"moreLanguages"), body, false);

  const search = $("#langSearch");
  const list = $("#langList");
  search.addEventListener("input", ()=>{
    const q = search.value.trim().toLowerCase();
    list.querySelectorAll(".lang-item").forEach(it=>{
      const code = it.getAttribute("data-lang") || "";
      const name = (LANGUAGES.find(x=>x.code===code)?.name || "").toLowerCase();
      const ok = !q || code.includes(q) || name.includes(q);
      it.style.display = ok ? "flex" : "none";
    });
  });

  list.addEventListener("click", async (e)=>{
    const it = e.target.closest(".lang-item");
    if (!it) return;
    const lang = it.getAttribute("data-lang") || "en";
    await applyLangChange(lang);
    closeModal();
  });
}

async function applyLangChange(lang){
  setLang(lang);
  buildLangDropdown();
  if (ME && ME.loggedIn) {
    try{
      await api("/api/settings", {
        method:"POST",
        headers:{ "Content-Type":"application/json" },
        body: JSON.stringify({ uiLanguage: lang })
      });
      ME = await api("/api/me");
    }catch{}
  }
  renderUser();
}

async function refreshMe(){
  ME = await api("/api/me");
  const desired = (ME.settings && ME.settings.uiLanguage) ? ME.settings.uiLanguage : detectInitialLang();
  setLang(desired);
  buildLangDropdown();
  renderUser();
}

// Simple toast (minimal)
function toast(msg){
  const el = document.createElement("div");
  el.className = "toast";
  el.textContent = msg;
  document.body.appendChild(el);
  setTimeout(()=>el.classList.add("show"), 10);
  setTimeout(()=>{ el.classList.remove("show"); setTimeout(()=>el.remove(), 250); }, 1600);
}

function bindUI(){
  showMenuOnTopHover();

  $("#langBtn").addEventListener("click", ()=>toggleDD($("#langDD")));
  $("#userBtn").addEventListener("click", ()=>toggleDD($("#userDD")));
  document.addEventListener("click", (e)=>{
    if (!$("#langDD").contains(e.target)) closeDD($("#langDD"));
    if (!$("#userDD").contains(e.target)) closeDD($("#userDD"));
  });

  $("#langPanel").addEventListener("click", async (e)=>{
    const more = e.target.closest("#moreLangsBtn");
    if (more) { closeDD($("#langDD")); openLanguagePicker(); return; }

    const item = e.target.closest(".dd-item[data-lang]");
    if (!item) return;
    const lang = item.getAttribute("data-lang") || "en";
    closeDD($("#langDD"));
    await applyLangChange(lang);
  });

  // login
  $("#loginGoogle").addEventListener("click", ()=>location.href="/api/auth/google");
  $("#loginGithub").addEventListener("click", ()=>location.href="/api/auth/github");
  $("#loginFacebook").addEventListener("click", ()=>location.href="/api/auth/facebook");
  $("#loginWeChat").addEventListener("click", ()=>location.href="/api/auth/wechat");

  // panels
  $("#openLyricBuilder").addEventListener("click", ()=>{ closeDD($("#userDD")); panelLyricBuilder(); });
  $("#openSettings").addEventListener("click", ()=>{ closeDD($("#userDD")); panelSettings(); });
  $("#openIntegrations").addEventListener("click", ()=>{ closeDD($("#userDD")); panelIntegrations(); });
  $("#openSubscribe").addEventListener("click", ()=>{ closeDD($("#userDD")); panelSubscribe(); });
  $("#openFeedback").addEventListener("click", ()=>{ closeDD($("#userDD")); panelFeedback(); });

  // logout
  $("#logoutBtn").addEventListener("click", async ()=>{
    closeDD($("#userDD"));
    try{ await api("/api/logout", { method:"POST" }); }catch{}
    await refreshMe();
  });

  // modal actions
  $("#modalClose").addEventListener("click", closeModal);
  $("#modal").addEventListener("click", (e)=>{ if (e.target.id==="modal") closeModal(); });

  $("#modalSave").addEventListener("click", async ()=>{
    const title = $("#modalTitle").textContent || "";
    try{
      if (!ME || !ME.loggedIn) { alert(t(LANG,"needLogin")); return; }

      if (title.includes("Settings") || title.includes("设置")) {
        const patch = {
          uiLanguage: LANG,
          site: {
            brandName: $("#f_brandName").value,
            tagline: $("#f_tagline").value,
            logoMainText: $("#f_logoMain").value,
            logoSubText: $("#f_logoSub").value,
            accentColor: $("#f_accent").value
          },
          visuals: {
            discSize: Number($("#f_disc").value || 360),
            aura: Number($("#f_aura").value || 18),
            breathSeconds: Number($("#f_breath").value || 2.8)
          }
        };
        await api("/api/settings", { method:"POST", headers:{ "Content-Type":"application/json" }, body: JSON.stringify(patch) });
        await refreshMe();
        alert(t(LANG,"saveOk"));
        closeModal();
        return;
      }

      if (title.includes("Integrations") || title.includes("接口")) {
        const social = [];
        document.querySelectorAll("input[data-prov]").forEach(inp=>{
          if (inp.checked) social.push(inp.getAttribute("data-prov"));
        });
        const tmpls = [];
        document.querySelectorAll("input[data-tpl]").forEach(inp=>{
          if (inp.checked) tmpls.push(inp.getAttribute("data-tpl"));
        });
        const patch = { integrations: { socialProviders: social, lyricTemplates: tmpls } };
        await api("/api/settings", { method:"POST", headers:{ "Content-Type":"application/json" }, body: JSON.stringify(patch) });
        await refreshMe();
        alert(t(LANG,"saveOk"));
        closeModal();
        return;
      }

      if (title.includes("Subscribe") || title.includes("订阅")) {
        const email = $("#sub_email").value;
        const plan = $("#sub_plan").value;
        await api("/api/subscribe", { method:"POST", headers:{ "Content-Type":"application/json" }, body: JSON.stringify({ email, plan, source:"panel" }) });
        alert(t(LANG,"sendOk"));
        closeModal();
        return;
      }

      if (title.includes("Feedback") || title.includes("反馈")) {
        const email = $("#fb_email").value;
        const page = $("#fb_page").value;
        const message = $("#fb_msg").value;
        await api("/api/feedback", { method:"POST", headers:{ "Content-Type":"application/json" }, body: JSON.stringify({ email, page, message }) });
        alert(t(LANG,"sendOk"));
        closeModal();
        return;
      }
    }catch(e){
      alert(`${t(LANG,"err")}: ${e.message||e}`);
    }
  });
}

(async function main(){
  bindUI();
  setLang(detectInitialLang());
  buildLangDropdown();

  try{
    await refreshMe();
  }catch(e){
    console.error(e);
  }
})();
EOF

  cat >"$PUB_DIR/styles.css" <<'EOF'
/* =========================
   CSS Studio — Stable UI (Param + i18n ready)
   public/styles.css
   ========================= */

:root{
  --bg: #050606;
  --fg: rgba(255,255,255,.92);
  --muted: rgba(255,255,255,.62);

  --accent: #00ff3a;
  --glow-outer: 0 0 140px rgba(0,255,58,.38), 0 0 280px rgba(0,255,58,.20);
  --glow-inner: 0 0 40px rgba(0,255,58,.22);

  --ring-size: 360px;
  --ring-border: 2px;

  --breath-seconds: 2.8s;
  --menu-height: 64px;
  --menu-edge: 16px;

  --pill-bg: rgba(255,255,255,.04);
  --pill-bd: rgba(255,255,255,.10);
  --pill-bd2: rgba(0,255,58,.18);
  --pill-shadow: 0 12px 40px rgba(0,0,0,.55);

  --title-breath: 2.8s;
}

*{box-sizing:border-box}
html,body{height:100%}
body{
  margin:0;
  font-family: ui-sans-serif, system-ui, -apple-system, Segoe UI, Roboto, Helvetica, Arial, "Apple Color Emoji", "Segoe UI Emoji";
  background: radial-gradient(1200px 900px at 50% 45%, rgba(0,255,58,.10), rgba(0,0,0,0) 55%),
              radial-gradient(900px 700px at 50% 70%, rgba(0,255,58,.07), rgba(0,0,0,0) 60%),
              var(--bg);
  color: var(--fg);
  overflow:hidden;
}
body::before{
  content:"";
  position:fixed; inset:0;
  background: radial-gradient(1200px 900px at 50% 40%, rgba(0,0,0,0), rgba(0,0,0,.62) 70%, rgba(0,0,0,.78) 100%);
  pointer-events:none;
}

.topbar{
  position:fixed; left:0; right:0; top:0;
  height: var(--menu-height);
  display:flex; align-items:center; justify-content:space-between;
  padding: 10px var(--menu-edge);
  z-index: 30;
  opacity:0; transform: translateY(-10px); pointer-events:none;
  transition: opacity .22s ease, transform .22s ease;
}
body.menu-visible .topbar{ opacity:1; transform: translateY(0); pointer-events:auto; }
.topbar::after{
  content:""; position:absolute; left:0; right:0; top:0; height:100%;
  background: linear-gradient(to bottom, rgba(255,255,255,.06), rgba(255,255,255,.02));
  border-bottom: 1px solid rgba(255,255,255,.08);
  backdrop-filter: blur(10px);
  -webkit-backdrop-filter: blur(10px);
  z-index:-1;
}
.topbar-hit{ position:fixed; left:0; right:0; top:0; height:120px; z-index:20; }

.pill{
  display:inline-flex; align-items:center; gap:10px;
  padding: 10px 14px;
  border-radius: 14px;
  background: var(--pill-bg);
  border: 1px solid var(--pill-bd);
  box-shadow: var(--pill-shadow);
  color: var(--fg);
  user-select:none;
}
.pill:hover{ border-color: rgba(255,255,255,.16); }
.pill .label{ font-size: 14px; letter-spacing:.2px; }
.pill .chev{ width:14px; height:14px; opacity:.75; transform: translateY(1px); }
.pill .ico{ width:18px; height:18px; opacity:.95; }
.pill.login{ border-color: var(--pill-bd2); }
.pill .badge{
  display:inline-flex; align-items:center; justify-content:center;
  width: 20px; height: 20px;
  border-radius: 999px;
  background: rgba(0,255,58,.12);
  border: 1px solid rgba(0,255,58,.18);
  box-shadow: 0 0 18px rgba(0,255,58,.18);
}

.dd{ position:relative; }
.dd-panel{
  position:absolute;
  top: calc(100% + 10px);
  min-width: 300px;
  border-radius: 16px;
  background: rgba(12,14,14,.72);
  border: 1px solid rgba(255,255,255,.10);
  box-shadow: 0 24px 80px rgba(0,0,0,.65);
  backdrop-filter: blur(14px);
  -webkit-backdrop-filter: blur(14px);
  padding: 10px;
  opacity:0; transform: translateY(-6px); pointer-events:none;
  transition: opacity .18s ease, transform .18s ease;
}
.dd.open .dd-panel{ opacity:1; transform: translateY(0); pointer-events:auto; }
.dd.right .dd-panel{ right:0; }
.dd.left  .dd-panel{ left:0; }

.dd-item{
  display:flex; align-items:center; gap:12px;
  padding: 12px 12px;
  border-radius: 12px;
  color: var(--fg);
  cursor:pointer;
}
.dd-item:hover{ background: rgba(255,255,255,.06); }
.dd-item .flag{ font-size: 18px; width: 22px; text-align:center; opacity:.95; }
.dd-item .dd-text{ display:flex; flex-direction:column; line-height:1.1; }
.dd-item .dd-title{ font-size:14px; }
.dd-item .dd-sub{ font-size:12px; color: var(--muted); margin-top:3px; }
.dd-item .dd-code{ margin-left:auto; font-size:12px; color: rgba(255,255,255,.60); }
.dd-sep{ height:1px; background: rgba(255,255,255,.08); margin: 8px 6px; }

.stage{
  position:relative;
  height:100%;
  display:flex;
  align-items:center;
  justify-content:center;
  padding: calc(var(--menu-height) + 40px) 16px 56px;
}
.brand{
  position:relative;
  display:flex;
  flex-direction:column;
  align-items:center;
  gap: 18px;
  transform: translateY(18px);
}

.ring{
  width: var(--ring-size);
  height: var(--ring-size);
  border-radius: 999px;
  position:relative;
  display:flex;
  align-items:center;
  justify-content:center;
  isolation:isolate;
}
.ring::before{
  content:"";
  position:absolute; inset:-32%;
  border-radius: 999px;
  background:
    radial-gradient(circle at 50% 50%,
      rgba(0,255,58,.00) 0%,
      rgba(0,255,58,.14) 35%,
      rgba(0,255,58,.24) 52%,
      rgba(0,255,58,.00) 70%);
  filter: blur(20px);
  opacity: .95;
  animation: auraPulse var(--breath-seconds) ease-in-out infinite;
  z-index:-2;
}
.ring::after{
  content:"";
  position:absolute; inset:0;
  border-radius: 999px;
  background:
    radial-gradient(140px 220px at 55% 35%, rgba(0,255,58,.60), rgba(0,255,58,0) 65%),
    radial-gradient(240px 180px at 35% 70%, rgba(0,170,40,.40), rgba(0,170,40,0) 68%),
    radial-gradient(260px 260px at 70% 65%, rgba(0,120,28,.30), rgba(0,120,28,0) 70%),
    radial-gradient(220px 220px at 40% 40%, rgba(0,60,14,.40), rgba(0,60,14,0) 62%),
    radial-gradient(circle at 50% 50%, rgba(0,255,58,.20), rgba(0,0,0,.92) 62%, rgba(0,0,0,.98) 100%);
  border: var(--ring-border) solid rgba(0,255,58,.34);
  box-shadow: var(--glow-inner), var(--glow-outer);
  animation: ringBreath var(--breath-seconds) ease-in-out infinite;
  z-index:-1;
}
.ring-halo{
  position:absolute;
  inset:-18%;
  border-radius:999px;
  background: radial-gradient(circle at 50% 50%,
    rgba(0,255,58,.22) 0%,
    rgba(0,255,58,.12) 40%,
    rgba(0,255,58,0) 70%);
  filter: blur(16px);
  opacity:.60;
  animation: auraPulse calc(var(--breath-seconds) * 1.06) ease-in-out infinite;
  z-index:-3;
}
@keyframes ringBreath{
  0%{ transform: scale(1); filter:saturate(1) brightness(1); }
  50%{ transform: scale(1.055); filter:saturate(1.15) brightness(1.18); }
  100%{ transform: scale(1); filter:saturate(1) brightness(1); }
}
@keyframes auraPulse{
  0%{ transform: scale(1); opacity:.82; }
  50%{ transform: scale(1.085); opacity:1; }
  100%{ transform: scale(1); opacity:.82; }
}

.logo{ text-align:center; transform: translateY(4px); }
.logo .main{
  font-weight: 800;
  letter-spacing: 8px;
  font-size: clamp(64px, 8vw, 92px);
  line-height: .9;
  text-shadow: 0 10px 40px rgba(0,0,0,.55);
}
.logo .sub{
  margin-top: 10px;
  font-size: clamp(16px, 2.2vw, 22px);
  letter-spacing: 10px;
  color: rgba(255,255,255,.74);
}
.tagline{
  font-size: 14px;
  letter-spacing:.4px;
  color: rgba(200,255,220,.74);
  text-align:center;
  max-width: 520px;
  line-height: 1.45;
  transform: translateY(-6px);
}

.site-title{
  font-size: 12px;
  letter-spacing: 0.34em;
  color: rgba(200,255,200,0.55);
  text-transform: uppercase;
  pointer-events: none;
  text-align:center;
  filter: drop-shadow(0 0 0 rgba(0,255,58,0));
  animation: titleGlow var(--title-breath) ease-in-out infinite;
  transform-origin:center;
}
.site-title.bright{ color: rgba(220,255,230,0.88); }
@keyframes titleGlow{
  0%{ filter: drop-shadow(0 0 6px rgba(0,255,58,.10)); opacity:.92; }
  50%{ filter: drop-shadow(0 0 16px rgba(0,255,58,.26)); opacity:1; }
  100%{ filter: drop-shadow(0 0 6px rgba(0,255,58,.10)); opacity:.92; }
}

.modal{
  position:fixed; inset:0;
  background: rgba(0,0,0,.55);
  backdrop-filter: blur(8px);
  -webkit-backdrop-filter: blur(8px);
  display:none;
  align-items:center;
  justify-content:center;
  z-index: 60;
  padding: 18px;
}
.modal.show{ display:flex; }
.modal-card{
  width:min(980px, 100%);
  max-height: min(84vh, 900px);
  overflow:auto;
  border-radius: 18px;
  background: rgba(12,14,14,.82);
  border: 1px solid rgba(255,255,255,.10);
  box-shadow: 0 30px 120px rgba(0,0,0,.70);
  padding: 16px;
}
.modal-title{
  font-size: 14px;
  letter-spacing:.2px;
  color: rgba(255,255,255,.90);
  margin: 4px 6px 12px;
}
.modal-body{ padding: 6px; }
.modal-actions{
  display:flex; justify-content:flex-end; gap:10px;
  padding: 10px 6px 6px;
}
.btn{
  display:inline-flex; align-items:center; justify-content:center;
  padding: 10px 14px;
  border-radius: 12px;
  background: rgba(255,255,255,.05);
  border: 1px solid rgba(255,255,255,.10);
  color: rgba(255,255,255,.90);
  cursor:pointer;
}
.btn:hover{ border-color: rgba(255,255,255,.18); }
.btn.primary{
  border-color: rgba(0,255,58,.22);
  background: rgba(0,255,58,.10);
  box-shadow: 0 0 22px rgba(0,255,58,.12);
}

.grid{ display:grid; grid-template-columns: 1fr; gap: 10px; }
.grid label{ font-size: 12px; color: rgba(255,255,255,.72); }
.grid input, .grid select, .grid textarea{
  width:100%;
  padding: 10px 12px;
  border-radius: 12px;
  border: 1px solid rgba(255,255,255,.10);
  background: rgba(255,255,255,.04);
  color: rgba(255,255,255,.92);
  outline:none;
}
.grid textarea{ resize: vertical; min-height: 120px; }
.sep{ height:1px; background: rgba(255,255,255,.08); margin: 4px 0; }
.hint{ font-size: 12px; color: rgba(255,255,255,.55); margin-top: 10px; padding: 0 4px; }
.hint .h-title{ color: rgba(255,255,255,.78); font-size:12px; margin-bottom:4px; }
.hint .h-sub{ color: rgba(255,255,255,.52); }

/* Settings lang inline */
.lang-inline{ display:flex; gap:10px; align-items:center; }
.lang-pill{
  flex:1;
  padding: 10px 12px;
  border-radius: 12px;
  border: 1px solid rgba(255,255,255,.10);
  background: rgba(255,255,255,.03);
  color: rgba(255,255,255,.90);
}
.lang-pill .muted{ color: rgba(255,255,255,.55); }

/* Language picker */
.lang-picker{ display:flex; flex-direction:column; gap:10px; }
.lang-search input{ width:100%; }
.lang-list{
  max-height: 420px;
  overflow:auto;
  border-radius: 12px;
  border: 1px solid rgba(255,255,255,.08);
}
.lang-item{
  display:flex;
  gap:10px;
  padding: 10px 12px;
  align-items:center;
  cursor:pointer;
}
.lang-item:hover{ background: rgba(255,255,255,.06); }
.lang-name{ flex:1; }
.lang-code{ color: rgba(255,255,255,.55); font-size:12px; }

/* Tabs */
.tabs{ display:flex; gap:8px; margin-bottom:10px; }
.tab{
  padding: 8px 10px;
  border-radius: 12px;
  border: 1px solid rgba(255,255,255,.10);
  background: rgba(255,255,255,.03);
  color: rgba(255,255,255,.86);
  cursor:pointer;
}
.tab.active{
  border-color: rgba(0,255,58,.22);
  background: rgba(0,255,58,.08);
}
.tabpane{ display:none; }
.tabpane.show{ display:block; }
.subnote{ font-size:12px; color: rgba(255,255,255,.60); margin: 6px 2px 10px; }

/* Rows + switches */
.row{
  display:flex;
  align-items:center;
  justify-content:space-between;
  gap:12px;
  padding: 10px 12px;
  border-radius: 12px;
  border: 1px solid rgba(255,255,255,.08);
  background: rgba(255,255,255,.03);
  margin-bottom: 8px;
}
.row-left{ display:flex; flex-direction:column; gap:4px; }
.row-title{ font-size: 13px; }
.row-sub{ font-size: 12px; color: rgba(255,255,255,.58); }

.switch{ position:relative; display:inline-block; width:44px; height:24px; }
.switch input{ opacity:0; width:0; height:0; }
.slider{
  position:absolute; cursor:pointer;
  top:0; left:0; right:0; bottom:0;
  background: rgba(255,255,255,.10);
  transition:.18s;
  border-radius: 999px;
  border: 1px solid rgba(255,255,255,.12);
}
.slider:before{
  position:absolute; content:"";
  height:18px; width:18px;
  left:3px; top:2px;
  background: rgba(255,255,255,.78);
  transition:.18s;
  border-radius: 999px;
}
.switch input:checked + .slider{
  background: rgba(0,255,58,.18);
  border-color: rgba(0,255,58,.26);
}
.switch input:checked + .slider:before{ transform: translateX(20px); background: rgba(230,255,238,.92); }

/* Lyric Builder */
.lyric-panel{ display:flex; flex-direction:column; gap:12px; }
.grid2{ display:grid; grid-template-columns: 1fr 1fr; gap:10px; }
.grid2 .span2{ grid-column: 1 / span 2; }
.ly-actions{ display:flex; flex-wrap:wrap; gap:10px; }
.lyric-editor{
  display:grid;
  grid-template-columns: 1fr;
  gap:10px;
}
.ly-block{
  border-radius: 14px;
  border: 1px solid rgba(255,255,255,.10);
  background: rgba(255,255,255,.03);
  padding: 10px;
}
.ly-title{
  font-size: 12px;
  color: rgba(255,255,255,.80);
  letter-spacing:.2px;
  margin: 2px 2px 8px;
}
.ly-block textarea{
  width:100%;
  padding: 10px 12px;
  border-radius: 12px;
  border: 1px solid rgba(255,255,255,.10);
  background: rgba(0,0,0,.18);
  color: rgba(255,255,255,.92);
  outline:none;
  resize: vertical;
}

.toast{
  position:fixed;
  left:50%;
  bottom: 22px;
  transform: translateX(-50%) translateY(8px);
  padding: 10px 14px;
  border-radius: 14px;
  background: rgba(12,14,14,.85);
  border: 1px solid rgba(255,255,255,.10);
  box-shadow: 0 22px 80px rgba(0,0,0,.65);
  color: rgba(255,255,255,.92);
  opacity:0;
  transition: opacity .18s ease, transform .18s ease;
  z-index: 80;
}
.toast.show{ opacity:1; transform: translateX(-50%) translateY(0); }

@media (max-width: 520px){
  :root{ --ring-size: 320px; --menu-edge: 12px; --menu-height: 60px; }
  .dd-panel{ min-width: 270px; }
  .pill{ padding: 10px 12px; border-radius: 14px; }
  .pill .label{ font-size: 13px; }
  .logo .main{ letter-spacing: 6px; }
  .logo .sub{ letter-spacing: 8px; }
  .tagline{ padding: 0 10px; }
  .grid2{ grid-template-columns: 1fr; }
  .grid2 .span2{ grid-column: 1 / span 1; }
}

@media (prefers-reduced-motion: reduce){
  .ring::before, .ring::after, .ring-halo{ animation: none !important; }
  .topbar, .dd-panel{ transition:none; }
  .site-title{ animation:none; }
}
EOF
}

write_systemd(){
  say "Writing systemd service: $SVC_FILE"
  cat >"$SVC_FILE" <<EOF
# Auto-generated by cssstudio_script.sh (single source of truth)
[Unit]
Description=CSS Studio Auth Service
After=network.target

[Service]
Type=simple
WorkingDirectory=$WEB_DIR
ExecStart=/usr/bin/node $WEB_DIR/server.cjs
Restart=always
RestartSec=2
EnvironmentFile=$ENV_FILE
Environment=NODE_ENV=production
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "$SVC_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SVC_NAME"
}

write_nginx(){
  say "Writing nginx site config: $NGINX_AVAIL"
  mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled || true
  cat >"$NGINX_AVAIL" <<'EOF'
# Auto-generated by cssstudio_script.sh
server {
  listen 80;
  server_name cssstudio.app www.cssstudio.app;
  location /.well-known/acme-challenge/ { root /var/www/html; }
  location / { return 301 https://$host$request_uri; }
}

server {
  listen 443 ssl http2;
  server_name cssstudio.app www.cssstudio.app;

  # If Certbot manages SSL, it will overwrite these. Otherwise set your cert paths:
  # ssl_certificate     /etc/letsencrypt/live/cssstudio.app/fullchain.pem;
  # ssl_certificate_key /etc/letsencrypt/live/cssstudio.app/privkey.pem;

  location / {
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;

    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Host $host;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;

    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
  }
}
EOF

  ln -sf "$NGINX_AVAIL" "$NGINX_ENABLED"

  if nginx -t >/dev/null 2>&1; then
    systemctl reload nginx >/dev/null 2>&1 || true
    say "nginx reloaded."
  else
    say "nginx -t failed (not reloading). If Certbot manages config, keep proxy there."
  fi
}

fix_perms(){
  say "Fixing permissions..."
  chown -R www-data:www-data "$APP_ROOT" || true
  chmod -R 755 "$APP_ROOT" || true
  chmod 600 "$ENV_FILE" || true
  chmod -R 775 "$DATA_DIR" || true
}

final_checks(){
  say "Final checks..."
  systemctl is-active "$SVC_NAME" >/dev/null 2>&1 || die "Service not active: $SVC_NAME"
  curl -sS http://127.0.0.1:3000/api/health | sed -n '1,120p' || true
  echo
  say "Try:"
  echo "  curl -sS https://cssstudio.app/api/health | sed -n '1,60p'"
  echo "  curl -sS https://cssstudio.app/api/me | sed -n '1,120p'"
  echo "  curl -sS https://cssstudio.app/api/debug/oauth_env | sed -n '1,120p'"
  echo "  open https://cssstudio.app/app"
  echo
  say "Lyric Builder:"
  echo "  Open top-right menu -> Lyric Builder -> select JingDian10 -> Generate -> Copy/Export"
  echo
  say "IMPORTANT: Ensure $ENV_FILE contains real OAuth IDs/secrets and CSS_BASE_URL=https://cssstudio.app"
}

main(){
  need_root
  ensure_cmd curl
  ensure_cmd node
  ensure_cmd npm
  ensure_cmd nginx

  make_dirs
  write_env_template
  install_deps
  write_server
  write_public
  fix_perms
  write_systemd
  write_nginx
  final_checks
  say "DONE (Full site rebuilt from this single script)."
}

main "$@"