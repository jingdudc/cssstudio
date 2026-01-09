#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# CSS Studio — One-shot Full Rebuild Mother Script (Near-Perfect)
# Target: cssstudio.service + https://cssstudio.app
# Principle: ONLY fix this script; it generates EVERYTHING end-to-end.
# ============================================================

APP_NAME="cssstudio"
DOMAIN="cssstudio.app"
BASE_DIR="/var/www/cssstudio"
WEB="${BASE_DIR}/web"
PUBLIC="${BASE_DIR}/public"
DATA="${BASE_DIR}/data"
ENV_DIR="/etc/cssstudio"
ENV_FILE="${ENV_DIR}/cssstudio.env"
SYSTEMD_UNIT="/etc/systemd/system/${APP_NAME}.service"
NGINX_SITE="/etc/nginx/sites-available/${DOMAIN}"
NGINX_LINK="/etc/nginx/sites-enabled/${DOMAIN}"

log(){ echo -e "[cssstudio_script] $*"; }
die(){ echo -e "[cssstudio_script][FATAL] $*" >&2; exit 1; }

need_root(){
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    die "Please run as root: sudo bash $0"
  fi
}

stop_service_first(){
  # User requirement: stop first, start at end.
  if command -v cssstudio-stop >/dev/null 2>&1; then
    log "Stopping via cssstudio-stop ..."
    cssstudio-stop || true
  fi
  log "Stopping systemd service ${APP_NAME} ..."
  systemctl stop "${APP_NAME}" 2>/dev/null || true
}

ensure_pkgs(){
  log "Installing system packages (node/npm/nginx/sqlite/cert tools if needed) ..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null
  apt-get install -y --no-install-recommends \
    ca-certificates curl git nginx sqlite3 openssl \
    nodejs npm \
    >/dev/null
}

ensure_dirs(){
  log "Ensuring directories ..."
  mkdir -p "${BASE_DIR}" "${WEB}" "${PUBLIC}" "${DATA}" "${ENV_DIR}"
  # We run node as www-data to match nginx; keep everything readable.
  chown -R www-data:www-data "${BASE_DIR}"
  chmod -R 755 "${BASE_DIR}"
  chmod 775 "${DATA}" || true
}

write_env_stub(){
  if [ ! -f "${ENV_FILE}" ]; then
    log "Creating env file template: ${ENV_FILE}"
    cat > "${ENV_FILE}" <<EOF
# CSS Studio runtime env (edit this file)
PORT=3000
CSS_BASE_URL=https://${DOMAIN}
CSS_SESSION_SECRET=change-me-please

# OAuth (set them before enabling providers)
CSS_GOOGLE_CLIENT_ID=
CSS_GOOGLE_CLIENT_SECRET=
CSS_GITHUB_CLIENT_ID=
CSS_GITHUB_CLIENT_SECRET=
CSS_FACEBOOK_CLIENT_ID=
CSS_FACEBOOK_CLIENT_SECRET=
CSS_WECHAT_CLIENT_ID=
CSS_WECHAT_CLIENT_SECRET=
CSS_WECHAT_MODE=qrconnect

# Optional: allow insecure callback testing (0/1)
CSS_DEV_INSECURE=0
EOF
    chmod 640 "${ENV_FILE}"
    chown root:www-data "${ENV_FILE}"
  else
    log "Env file exists: ${ENV_FILE} (kept as-is)"
  fi
}

write_web_package_json(){
  log "Writing web/package.json (always overwrite for deterministic rebuild) ..."
  cat > "${WEB}/package.json" <<'EOF'
{
  "name": "cssstudio",
  "private": true,
  "type": "commonjs",
  "scripts": { "start": "node server.cjs" },
  "dependencies": {
    "express": "^4.19.2",
    "cookie-parser": "^1.4.6",
    "node-fetch": "^2.7.0",
    "sqlite3": "^5.1.7"
  }
}
EOF
  chown www-data:www-data "${WEB}/package.json"
}

install_deps_and_selfcheck(){
  log "Installing node deps (mother script owns runtime deps) ..."
  cd "${WEB}" || die "cd ${WEB} failed"

  # Clean install to avoid missing module surprises
  rm -rf node_modules package-lock.json 2>/dev/null || true

  npm install --omit=dev || die "npm install failed"

  # Hard-ensure critical deps (prevents 'Cannot find module node-fetch' ever again)
  npm install --omit=dev node-fetch@2 cookie-parser express sqlite3 \
    || die "ensure deps failed"

  # Self-check so systemd won't flap
  node -e "require('node-fetch'); require('express'); require('sqlite3'); require('cookie-parser'); console.log('deps ok')" \
    || die "deps missing after install"

  chown -R www-data:www-data "${WEB}/node_modules" "${WEB}/package-lock.json" 2>/dev/null || true
}

write_server_cjs(){
  log "Writing web/server.cjs ..."
  cat > "${WEB}/server.cjs" <<'EOF'
/* CSS Studio server.cjs — Express + SQLite + OAuth + Settings + Subscribe + Feedback */
const path = require("path");
const crypto = require("crypto");
const express = require("express");
const cookieParser = require("cookie-parser");
const fetch = require("node-fetch"); // v2 (CommonJS)
const sqlite3 = require("sqlite3").verbose();

const PORT = process.env.PORT ? Number(process.env.PORT) : 3000;
const BASE_URL = (process.env.CSS_BASE_URL || "").trim(); // e.g. https://cssstudio.app
const SESSION_SECRET = (process.env.CSS_SESSION_SECRET || "change-me").trim();
const DEV_INSECURE = String(process.env.CSS_DEV_INSECURE || "0") === "1";

const app = express();

// --- middleware ---
app.disable("x-powered-by");
app.set("trust proxy", 1);

// JSON parse: tolerant (avoid 500 when non-json is posted)
app.use(express.text({ type: "*/*", limit: "2mb" }));
app.use((req, res, next) => {
  const ct = (req.headers["content-type"] || "").toLowerCase();
  if (ct.includes("application/json")) {
    try {
      req.body = req.body ? JSON.parse(req.body) : {};
    } catch (e) {
      return res.status(400).json({ ok:false, error:"INVALID_JSON" });
    }
  } else if (ct.includes("application/x-www-form-urlencoded")) {
    req.body = Object.fromEntries(new URLSearchParams(String(req.body || "")));
  } else {
    // leave as string
  }
  next();
});
app.use(cookieParser());

// --- sqlite ---
const DB_PATH = path.join(__dirname, "..", "data", "cssstudio.sqlite");
const db = new sqlite3.Database(DB_PATH);
db.serialize(() => {
  db.run(`CREATE TABLE IF NOT EXISTS users(
    id TEXT PRIMARY KEY,
    provider TEXT NOT NULL,
    provider_id TEXT NOT NULL,
    email TEXT,
    name TEXT,
    avatar TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  )`);
  db.run(`CREATE UNIQUE INDEX IF NOT EXISTS idx_users_provider ON users(provider, provider_id)`);

  db.run(`CREATE TABLE IF NOT EXISTS sessions(
    sid TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
  )`);
  db.run(`CREATE INDEX IF NOT EXISTS idx_sessions_user ON sessions(user_id)`);

  db.run(`CREATE TABLE IF NOT EXISTS settings(
    k TEXT PRIMARY KEY,
    v TEXT NOT NULL,
    updated_at INTEGER NOT NULL
  )`);

  db.run(`CREATE TABLE IF NOT EXISTS feedback(
    id TEXT PRIMARY KEY,
    user_id TEXT,
    message TEXT NOT NULL,
    meta TEXT NOT NULL,
    created_at INTEGER NOT NULL
  )`);

  db.run(`CREATE TABLE IF NOT EXISTS subscribe(
    id TEXT PRIMARY KEY,
    user_id TEXT,
    email TEXT NOT NULL,
    lang TEXT,
    created_at INTEGER NOT NULL
  )`);
});

function now(){ return Date.now(); }
function rid(n=16){ return crypto.randomBytes(n).toString("hex"); }

function cookieOpts(){
  // Must work behind nginx https; allow DEV_INSECURE if needed
  const secure = DEV_INSECURE ? false : true;
  return { httpOnly:true, secure, sameSite:"Lax", path:"/" };
}

function getBaseUrl(req){
  // Prefer env; else infer from headers
  if (BASE_URL) return BASE_URL.replace(/\/+$/, "");
  const proto = (req.headers["x-forwarded-proto"] || req.protocol || "http").toString().split(",")[0].trim();
  const host = (req.headers["x-forwarded-host"] || req.headers["host"] || "").toString().split(",")[0].trim();
  return `${proto}://${host}`.replace(/\/+$/, "");
}

function setSessionCookie(res, sid){
  res.cookie("css_session", sid, { ...cookieOpts(), maxAge: 1000*60*60*24*30 });
}
function clearAllCookies(res){
  const names = ["css_session","css_g_state","css_gh_state","css_fb_state","css_wx_state"];
  for (const n of names) res.cookie(n, "", { ...cookieOpts(), maxAge: 0 });
}

function sessionFromReq(req){
  const sid = (req.cookies && req.cookies.css_session) ? String(req.cookies.css_session) : "";
  return sid && /^[a-f0-9]{32,}$/.test(sid) ? sid : "";
}

function requireUser(req, res, next){
  const sid = sessionFromReq(req);
  if (!sid) return res.status(401).json({ ok:false, error:"NOT_LOGGED_IN" });
  db.get(`SELECT s.sid, s.user_id, u.name, u.email, u.avatar, u.provider
          FROM sessions s JOIN users u ON u.id=s.user_id
          WHERE s.sid=? AND s.expires_at>?`, [sid, now()], (err, row) => {
    if (err || !row) return res.status(401).json({ ok:false, error:"NOT_LOGGED_IN" });
    req.user = { id: row.user_id, name: row.name, email: row.email, avatar: row.avatar, provider: row.provider };
    next();
  });
}

function upsertUser({provider, provider_id, email, name, avatar}, cb){
  const id = crypto.createHash("sha256").update(`${provider}:${provider_id}`).digest("hex").slice(0,24);
  const t = now();
  db.run(
    `INSERT INTO users(id,provider,provider_id,email,name,avatar,created_at,updated_at)
     VALUES(?,?,?,?,?,?,?,?)
     ON CONFLICT(id) DO UPDATE SET email=excluded.email, name=excluded.name, avatar=excluded.avatar, updated_at=excluded.updated_at`,
    [id, provider, provider_id, email||"", name||"", avatar||"", t, t],
    (err) => cb(err, id)
  );
}

function createSession(user_id, cb){
  const sid = rid(24);
  const t = now();
  const exp = t + 1000*60*60*24*30;
  db.run(`INSERT INTO sessions(sid,user_id,created_at,expires_at) VALUES(?,?,?,?)`, [sid, user_id, t, exp], (err) => {
    cb(err, sid);
  });
}

// ---- settings defaults ----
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
    discSizeDesktopRatio: 0.20, // desktop logo width = 1/5
    discSizeMobileRatio: 0.33,  // mobile logo width = 1/3
    aura: 18,
    breathSeconds: 2.8,
    swirl: 0.18,
    drift: 0.12,
    bgPreset: "green_mystic",
    menuAutoHideSecondsLoggedOut: 5
  },
  audio: {
    captureSecondsOptions: [3,6,10,15],
    defaultCaptureSeconds: 6,
    fftSize: 1024,
    sensitivity: 1.0
  },
  advanced: {
    enableExperimentalPanels: true,
    enableProviders: { google:true, github:true, facebook:true, wechat:true },
    keepTopMenuLoggedIn: true
  }
};

function loadSettings(cb){
  db.get(`SELECT v FROM settings WHERE k='app_settings'`, [], (err, row) => {
    if (err) return cb(err);
    if (!row) return cb(null, DEFAULT_SETTINGS);
    try {
      const v = JSON.parse(row.v);
      // shallow merge
      cb(null, { ...DEFAULT_SETTINGS, ...v });
    } catch(e){
      cb(null, DEFAULT_SETTINGS);
    }
  });
}
function saveSettings(nextSettings, cb){
  const t = now();
  const v = JSON.stringify(nextSettings);
  db.run(`INSERT INTO settings(k,v,updated_at) VALUES('app_settings',?,?)
          ON CONFLICT(k) DO UPDATE SET v=excluded.v, updated_at=excluded.updated_at`, [v,t], cb);
}

// ---- static ----
app.use("/app", express.static(path.join(__dirname, "..", "public"), { maxAge: "5m" }));
app.get("/", (req,res)=> res.redirect("/app/"));

// ---- health ----
app.get("/api/health", (req,res)=> res.json({ ok:true, service:"cssstudio", ts: now() }));

// ---- me ----
app.get("/api/me", (req,res)=>{
  const sid = sessionFromReq(req);
  loadSettings((err, settings)=>{
    if (err) return res.status(500).json({ ok:false, error:"SETTINGS_FAIL" });
    if (!sid) return res.json({ ok:true, loggedIn:false, user:null, settings });
    db.get(`SELECT s.sid, s.user_id, u.name, u.email, u.avatar, u.provider
            FROM sessions s JOIN users u ON u.id=s.user_id
            WHERE s.sid=? AND s.expires_at>?`, [sid, now()], (e,row)=>{
      if (e || !row) return res.json({ ok:true, loggedIn:false, user:null, settings });
      res.json({ ok:true, loggedIn:true, user:{ id:row.user_id, name:row.name, email:row.email, avatar:row.avatar, provider:row.provider }, settings });
    });
  });
});

// ---- logout ----
app.get("/api/logout", (req,res)=>{
  const sid = sessionFromReq(req);
  if (sid) db.run(`DELETE FROM sessions WHERE sid=?`, [sid], ()=>{});
  clearAllCookies(res);
  res.json({ ok:true });
});

// ---- settings ----
app.get("/api/settings", (req,res)=>{
  loadSettings((err, settings)=>{
    if (err) return res.status(500).json({ ok:false, error:"SETTINGS_FAIL" });
    res.json({ ok:true, settings });
  });
});
app.post("/api/settings", (req,res)=>{
  if (!req.body || typeof req.body !== "object") return res.status(400).json({ ok:false, error:"BAD_BODY" });
  loadSettings((err, cur)=>{
    if (err) return res.status(500).json({ ok:false, error:"SETTINGS_FAIL" });
    const merged = { ...cur, ...req.body };
    saveSettings(merged, (e)=>{
      if (e) return res.status(500).json({ ok:false, error:"SETTINGS_SAVE_FAIL" });
      res.json({ ok:true, settings: merged });
    });
  });
});

// ---- feedback ----
app.post("/api/feedback", (req,res)=>{
  const msg = (req.body && req.body.message) ? String(req.body.message).trim() : "";
  if (!msg) return res.status(400).json({ ok:false, error:"MISSING_MESSAGE" });
  const meta = JSON.stringify({ ua:req.headers["user-agent"]||"", ip:req.ip||"", t:now() });
  const id = rid(12);
  const sid = sessionFromReq(req);
  if (!sid){
    db.run(`INSERT INTO feedback(id,user_id,message,meta,created_at) VALUES(?,?,?,?,?)`, [id,"",msg,meta,now()], ()=>{
      res.json({ ok:true, id });
    });
    return;
  }
  db.get(`SELECT user_id FROM sessions WHERE sid=? AND expires_at>?`, [sid, now()], (e,row)=>{
    const uid = row ? row.user_id : "";
    db.run(`INSERT INTO feedback(id,user_id,message,meta,created_at) VALUES(?,?,?,?,?)`, [id,uid,msg,meta,now()], ()=>{
      res.json({ ok:true, id });
    });
  });
});

// ---- subscribe ----
app.post("/api/subscribe", (req,res)=>{
  const email = (req.body && req.body.email) ? String(req.body.email).trim() : "";
  const lang = (req.body && req.body.lang) ? String(req.body.lang).trim() : "";
  if (!email || !email.includes("@")) return res.status(400).json({ ok:false, error:"BAD_EMAIL" });
  const id = rid(12);
  const sid = sessionFromReq(req);
  const insert = (uid)=>{
    db.run(`INSERT INTO subscribe(id,user_id,email,lang,created_at) VALUES(?,?,?,?,?)`, [id,uid||"",email,lang||"",now()], ()=>{
      res.json({ ok:true, id });
    });
  };
  if (!sid) return insert("");
  db.get(`SELECT user_id FROM sessions WHERE sid=? AND expires_at>?`, [sid, now()], (e,row)=> insert(row ? row.user_id : ""));
});

// ============================================================
// OAuth helpers
// ============================================================
function mustEnv(name){
  const v = (process.env[name]||"").trim();
  if (!v) throw new Error(`Missing ${name}`);
  return v;
}
function setStateCookie(res, name, state){
  res.cookie(name, state, { ...cookieOpts(), maxAge: 1000*60*10 });
}
function readStateCookie(req, name){
  return (req.cookies && req.cookies[name]) ? String(req.cookies[name]) : "";
}

async function fetchJson(url, opts){
  const r = await fetch(url, opts);
  const txt = await r.text();
  let j = null;
  try { j = JSON.parse(txt); } catch(e){ j = null; }
  return { ok:r.ok, status:r.status, text:txt, json:j };
}
async function fetchForm(url, formObj, extraHeaders={}){
  const body = new URLSearchParams(formObj);
  return fetchJson(url, {
    method:"POST",
    headers: { "content-type":"application/x-www-form-urlencoded", ...extraHeaders },
    body
  });
}

function finishLogin(req, res, provider, provider_id, email, name, avatar){
  upsertUser({provider, provider_id, email, name, avatar}, (err, uid)=>{
    if (err) return res.status(500).send("DB user upsert failed");
    createSession(uid, (e, sid)=>{
      if (e) return res.status(500).send("DB session failed");
      setSessionCookie(res, sid);
      // Go back to app
      res.redirect("/app/?login=ok");
    });
  });
}

// ---- Google ----
app.get("/api/auth/google", (req,res)=>{
  try {
    const base = getBaseUrl(req);
    const client_id = mustEnv("CSS_GOOGLE_CLIENT_ID");
    const state = rid(24);
    setStateCookie(res, "css_g_state", state);
    const redirect_uri = `${base}/oauth/google/callback`;
    const u = new URL("https://accounts.google.com/o/oauth2/v2/auth");
    u.searchParams.set("client_id", client_id);
    u.searchParams.set("redirect_uri", redirect_uri);
    u.searchParams.set("response_type", "code");
    u.searchParams.set("scope", "openid email profile");
    u.searchParams.set("state", state);
    u.searchParams.set("prompt", "select_account");
    res.redirect(u.toString());
  } catch(e){
    res.status(500).send(String(e.message||e));
  }
});

app.get("/oauth/google/callback", async (req,res)=>{
  try {
    const base = getBaseUrl(req);
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const cookieState = readStateCookie(req, "css_g_state");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !cookieState || state !== cookieState) return res.status(400).send("Bad state");
    const client_id = mustEnv("CSS_GOOGLE_CLIENT_ID");
    const client_secret = mustEnv("CSS_GOOGLE_CLIENT_SECRET");
    const redirect_uri = `${base}/oauth/google/callback`;

    const tok = await fetchForm("https://oauth2.googleapis.com/token", {
      code, client_id, client_secret, redirect_uri, grant_type:"authorization_code"
    });
    if (!tok.ok || !tok.json) return res.status(500).send("Token exchange failed");
    const access_token = tok.json.access_token;
    const prof = await fetchJson("https://www.googleapis.com/oauth2/v3/userinfo", {
      headers: { Authorization: `Bearer ${access_token}` }
    });
    if (!prof.ok || !prof.json) return res.status(500).send("Profile fetch failed");
    const p = prof.json;
    finishLogin(req, res, "google", String(p.sub||""), String(p.email||""), String(p.name||""), String(p.picture||""));
  } catch(e){
    res.status(500).send(String(e.message||e));
  }
});

// ---- GitHub ----
app.get("/api/auth/github", (req,res)=>{
  try {
    const base = getBaseUrl(req);
    const client_id = mustEnv("CSS_GITHUB_CLIENT_ID");
    const state = rid(24);
    setStateCookie(res, "css_gh_state", state);
    const redirect_uri = `${base}/oauth/github/callback`;
    const u = new URL("https://github.com/login/oauth/authorize");
    u.searchParams.set("client_id", client_id);
    u.searchParams.set("redirect_uri", redirect_uri);
    u.searchParams.set("scope", "read:user user:email");
    u.searchParams.set("state", state);
    res.redirect(u.toString());
  } catch(e){
    res.status(500).send(String(e.message||e));
  }
});

app.get("/oauth/github/callback", async (req,res)=>{
  try {
    const base = getBaseUrl(req);
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const cookieState = readStateCookie(req, "css_gh_state");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !cookieState || state !== cookieState) return res.status(400).send("Bad state");
    const client_id = mustEnv("CSS_GITHUB_CLIENT_ID");
    const client_secret = mustEnv("CSS_GITHUB_CLIENT_SECRET");
    const redirect_uri = `${base}/oauth/github/callback`;

    const tok = await fetchJson("https://github.com/login/oauth/access_token", {
      method:"POST",
      headers: { "accept":"application/json", "content-type":"application/json" },
      body: JSON.stringify({ client_id, client_secret, code, redirect_uri, state })
    });
    if (!tok.ok || !tok.json) return res.status(500).send("Token exchange failed");
    const access_token = tok.json.access_token;

    const prof = await fetchJson("https://api.github.com/user", {
      headers: { Authorization: `Bearer ${access_token}`, "User-Agent":"cssstudio" }
    });
    if (!prof.ok || !prof.json) return res.status(500).send("Profile fetch failed");

    // email might be null, attempt /user/emails
    let email = String(prof.json.email||"");
    if (!email) {
      const em = await fetchJson("https://api.github.com/user/emails", {
        headers: { Authorization: `Bearer ${access_token}`, "User-Agent":"cssstudio" }
      });
      if (em.ok && Array.isArray(em.json)) {
        const primary = em.json.find(x=>x && x.primary) || em.json[0];
        email = primary ? String(primary.email||"") : "";
      }
    }
    finishLogin(req, res, "github", String(prof.json.id||""), email, String(prof.json.name||prof.json.login||""), String(prof.json.avatar_url||""));
  } catch(e){
    res.status(500).send(String(e.message||e));
  }
});

// ---- Facebook (OAuth) ----
app.get("/api/auth/facebook", (req,res)=>{
  try {
    const base = getBaseUrl(req);
    const client_id = mustEnv("CSS_FACEBOOK_CLIENT_ID");
    const state = rid(24);
    setStateCookie(res, "css_fb_state", state);
    const redirect_uri = `${base}/oauth/facebook/callback`;
    const u = new URL("https://www.facebook.com/v20.0/dialog/oauth");
    u.searchParams.set("client_id", client_id);
    u.searchParams.set("redirect_uri", redirect_uri);
    u.searchParams.set("state", state);
    u.searchParams.set("scope", "public_profile,email");
    res.redirect(u.toString());
  } catch(e){
    res.status(500).send(String(e.message||e));
  }
});

app.get("/oauth/facebook/callback", async (req,res)=>{
  try {
    const base = getBaseUrl(req);
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const cookieState = readStateCookie(req, "css_fb_state");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !cookieState || state !== cookieState) return res.status(400).send("Bad state");
    const client_id = mustEnv("CSS_FACEBOOK_CLIENT_ID");
    const client_secret = mustEnv("CSS_FACEBOOK_CLIENT_SECRET");
    const redirect_uri = `${base}/oauth/facebook/callback`;

    const tokUrl = new URL("https://graph.facebook.com/v20.0/oauth/access_token");
    tokUrl.searchParams.set("client_id", client_id);
    tokUrl.searchParams.set("client_secret", client_secret);
    tokUrl.searchParams.set("redirect_uri", redirect_uri);
    tokUrl.searchParams.set("code", code);

    const tok = await fetchJson(tokUrl.toString(), { method:"GET" });
    if (!tok.ok || !tok.json) return res.status(500).send("Token exchange failed");
    const access_token = tok.json.access_token;

    const profUrl = new URL("https://graph.facebook.com/me");
    profUrl.searchParams.set("fields", "id,name,email,picture.type(large)");
    profUrl.searchParams.set("access_token", access_token);
    const prof = await fetchJson(profUrl.toString(), { method:"GET" });
    if (!prof.ok || !prof.json) return res.status(500).send("Profile fetch failed");
    const p = prof.json;
    const avatar = (p.picture && p.picture.data && p.picture.data.url) ? String(p.picture.data.url) : "";
    finishLogin(req, res, "facebook", String(p.id||""), String(p.email||""), String(p.name||""), avatar);
  } catch(e){
    res.status(500).send(String(e.message||e));
  }
});

// ---- WeChat (QRConnect + OAuth2) ----
// Note: WeChat has multiple modes; we implement a practical QRConnect path.
// Env: CSS_WECHAT_MODE=qrconnect (default)
app.get("/api/auth/wechat", (req,res)=>{
  try {
    const base = getBaseUrl(req);
    const appid = mustEnv("CSS_WECHAT_CLIENT_ID");
    const mode = String(process.env.CSS_WECHAT_MODE || "qrconnect").trim().toLowerCase();
    const state = rid(24);
    setStateCookie(res, "css_wx_state", state);
    const redirect_uri = encodeURIComponent(`${base}/oauth/wechat/callback`);

    if (mode === "qrconnect") {
      const u = `https://open.weixin.qq.com/connect/qrconnect?appid=${encodeURIComponent(appid)}&redirect_uri=${redirect_uri}&response_type=code&scope=snsapi_login&state=${encodeURIComponent(state)}#wechat_redirect`;
      return res.redirect(u);
    }
    // fallback to oauth2 (mobile)
    const u2 = `https://open.weixin.qq.com/connect/oauth2/authorize?appid=${encodeURIComponent(appid)}&redirect_uri=${redirect_uri}&response_type=code&scope=snsapi_userinfo&state=${encodeURIComponent(state)}#wechat_redirect`;
    res.redirect(u2);
  } catch(e){
    res.status(500).send(String(e.message||e));
  }
});

app.get("/oauth/wechat/callback", async (req,res)=>{
  try {
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const cookieState = readStateCookie(req, "css_wx_state");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !cookieState || state !== cookieState) return res.status(400).send("Bad state");

    const appid = mustEnv("CSS_WECHAT_CLIENT_ID");
    const secret = mustEnv("CSS_WECHAT_CLIENT_SECRET");

    // 1) access_token
    const tokUrl = new URL("https://api.weixin.qq.com/sns/oauth2/access_token");
    tokUrl.searchParams.set("appid", appid);
    tokUrl.searchParams.set("secret", secret);
    tokUrl.searchParams.set("code", code);
    tokUrl.searchParams.set("grant_type", "authorization_code");
    const tok = await fetchJson(tokUrl.toString(), { method:"GET" });
    if (!tok.ok || !tok.json) return res.status(500).send("WeChat token exchange failed");
    if (tok.json.errcode) return res.status(500).send(`WeChat token error: ${tok.json.errcode}`);

    const access_token = tok.json.access_token;
    const openid = tok.json.openid;

    // 2) userinfo
    const uiUrl = new URL("https://api.weixin.qq.com/sns/userinfo");
    uiUrl.searchParams.set("access_token", access_token);
    uiUrl.searchParams.set("openid", openid);
    uiUrl.searchParams.set("lang", "zh_CN");
    const prof = await fetchJson(uiUrl.toString(), { method:"GET" });
    if (!prof.ok || !prof.json) return res.status(500).send("WeChat userinfo failed");
    if (prof.json.errcode) return res.status(500).send(`WeChat userinfo error: ${prof.json.errcode}`);

    const p = prof.json;
    finishLogin(req, res, "wechat", String(p.openid||openid||""), "", String(p.nickname||""), String(p.headimgurl||""));
  } catch(e){
    res.status(500).send(String(e.message||e));
  }
});

// providers overview
app.get("/api/providers", (req,res)=>{
  const r = (k)=> !!(process.env[k] && String(process.env[k]).trim());
  res.json({
    ok:true,
    google: r("CSS_GOOGLE_CLIENT_ID") && r("CSS_GOOGLE_CLIENT_SECRET"),
    github: r("CSS_GITHUB_CLIENT_ID") && r("CSS_GITHUB_CLIENT_SECRET"),
    facebook: r("CSS_FACEBOOK_CLIENT_ID") && r("CSS_FACEBOOK_CLIENT_SECRET"),
    wechat: r("CSS_WECHAT_CLIENT_ID") && r("CSS_WECHAT_CLIENT_SECRET")
  });
});

app.listen(PORT, "127.0.0.1", ()=>{
  console.log(`[cssstudio] listening on http://127.0.0.1:${PORT}`);
});
EOF
  chown www-data:www-data "${WEB}/server.cjs"
  chmod 644 "${WEB}/server.cjs"
}

write_frontend(){
  log "Writing public files (UI + panels + i18n + lyric builder) ..."

  cat > "${PUBLIC}/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1"/>
  <title>CSS Studio</title>
  <link rel="stylesheet" href="./styles.css"/>
</head>
<body>
  <div id="bg"></div>

  <header id="topbar" class="topbar hidden">
    <div class="left">
      <button id="langBtn" class="pill">EN</button>
      <div id="langMenu" class="menu hidden"></div>
    </div>
    <div class="center">
      <div class="brand">CSS STUDIO</div>
    </div>
    <div class="right">
      <button id="menuBtn" class="pill">Menu</button>
      <div id="menu" class="menu hidden"></div>
    </div>
  </header>

  <main id="stage">
    <div id="logoWrap" class="logo-wrap">
      <div id="disc" class="disc">
        <div class="disc-inner">
          <div class="disc-main" id="logoMain">CSS</div>
          <div class="disc-sub" id="logoSub">STUDIO</div>
        </div>
        <div class="aura" id="aura"></div>
      </div>
      <div id="tagline" class="tagline">Say “CSS”, witness the miracle.</div>
    </div>

    <section id="panelHost" class="panel-host hidden">
      <div id="panelTitle" class="panel-title"></div>
      <div id="panelBody" class="panel-body"></div>
    </section>
  </main>

  <script src="./app.js"></script>
</body>
</html>
EOF

  cat > "${PUBLIC}/styles.css" <<'EOF'
:root{
  --accent:#00ff3a;
  --bg:#030604;
  --glass: rgba(20,24,20,.72);
  --glass2: rgba(10,12,10,.55);
  --text: rgba(240,255,240,.92);
  --muted: rgba(240,255,240,.62);

  --disc-desktop-ratio: .20; /* width=1/5 */
  --disc-mobile-ratio: .33;  /* width=1/3 */
  --aura: 18px;
  --breath: 2.8s;

  --panel-w: min(920px, 92vw);
  --panel-h: min(560px, 70vh);
}

*{ box-sizing:border-box; }
html,body{ height:100%; }
body{
  margin:0;
  background: radial-gradient(ellipse at center, rgba(0,255,58,.10), transparent 60%), var(--bg);
  color:var(--text);
  font-family: ui-sans-serif, system-ui, -apple-system, Segoe UI, Roboto, Helvetica, Arial;
  overflow:hidden;
}

#bg{
  position:fixed; inset:0;
  background:
    radial-gradient(ellipse at center, rgba(0,255,58,.10), transparent 55%),
    radial-gradient(circle at 40% 60%, rgba(0,255,58,.08), transparent 55%),
    radial-gradient(circle at 70% 35%, rgba(0,255,58,.06), transparent 55%);
  filter: blur(0px);
  pointer-events:none;
}

.topbar{
  position:fixed; top:0; left:0; right:0;
  display:flex; align-items:center; justify-content:space-between;
  padding: 12px 18px;
  z-index:50;
}
.topbar.hidden{ opacity:0; pointer-events:none; transform: translateY(-8px); transition: .25s; }
.topbar:not(.hidden){ opacity:1; pointer-events:auto; transform:none; transition: .25s; }

.brand{ letter-spacing:.36em; font-size:12px; opacity:.65; }

.pill{
  background: rgba(30,36,30,.6);
  border: 1px solid rgba(0,255,58,.22);
  color: var(--text);
  border-radius: 999px;
  padding: 10px 12px;
  cursor:pointer;
  user-select:none;
}

.menu{
  position:absolute;
  margin-top:10px;
  width: 260px;
  background: var(--glass);
  border: 1px solid rgba(0,255,58,.18);
  border-radius: 14px;
  padding: 10px;
  box-shadow: 0 18px 60px rgba(0,0,0,.5);
  backdrop-filter: blur(14px);
}
.menu.hidden{ display:none; }

.menu .item{
  display:flex; align-items:center; justify-content:space-between;
  padding: 10px 10px;
  border-radius: 10px;
  cursor:pointer;
}
.menu .item:hover{ background: rgba(0,255,58,.08); }
.menu .item .sub{ color:var(--muted); font-size:12px; }
.menu .sep{ height:1px; background: rgba(255,255,255,.06); margin:8px 0; }

#stage{
  height:100%;
  display:flex;
  align-items:center;
  justify-content:center;
  padding-top: 24px;
}

.logo-wrap{
  display:flex;
  flex-direction:column;
  align-items:center;
  justify-content:center;
  gap: 16px;
  transform: translateY(12px);
}

.disc{
  position:relative;
  width: calc(var(--disc-desktop-ratio) * 100vw);
  max-width: 420px;
  aspect-ratio: 1 / 1;
  border-radius: 999px;
  background: radial-gradient(circle at 50% 45%, rgba(0,255,58,.35), rgba(0,0,0,.85) 62%);
  box-shadow:
    0 0 0 1px rgba(0,255,58,.18) inset,
    0 0 90px rgba(0,255,58,.25);
  animation: breath var(--breath) ease-in-out infinite;
}
.disc.logged-in{ animation: breath var(--breath) ease-in-out infinite, spin 18s linear infinite; }

.disc-inner{
  position:absolute; inset:0;
  display:flex;
  flex-direction:column;
  align-items:center;
  justify-content:center;
}
.disc-main{ font-size: 68px; font-weight: 800; letter-spacing:.04em; }
.disc-sub{ font-size: 14px; letter-spacing:.55em; opacity:.75; margin-top:8px; }

.aura{
  position:absolute; inset: -18%;
  border-radius:999px;
  background: radial-gradient(circle, rgba(0,255,58,.18), transparent 60%);
  filter: blur(var(--aura));
  pointer-events:none;
  opacity:.9;
}

.tagline{ font-size: 12px; opacity:.7; }

.panel-host{
  position:absolute;
  width: var(--panel-w);
  height: var(--panel-h);
  background: var(--glass2);
  border: 1px solid rgba(0,255,58,.18);
  border-radius: 16px;
  box-shadow: 0 18px 80px rgba(0,0,0,.55);
  backdrop-filter: blur(14px);
  padding: 16px;
  z-index:20;
}
.panel-host.hidden{ display:none; }

.panel-title{ font-weight:700; margin-bottom: 10px; }
.panel-body{ height: calc(100% - 28px); overflow:auto; padding-right: 8px; }

.kv{ display:grid; grid-template-columns: 140px 1fr; gap: 10px; margin: 10px 0; }
.kv input, .kv select, textarea{
  width:100%;
  background: rgba(0,0,0,.25);
  border: 1px solid rgba(0,255,58,.16);
  border-radius: 10px;
  padding: 10px;
  color: var(--text);
}
textarea{ min-height:120px; resize:vertical; }
.btn{
  background: rgba(0,255,58,.15);
  border: 1px solid rgba(0,255,58,.25);
  color: var(--text);
  border-radius: 10px;
  padding: 10px 12px;
  cursor:pointer;
}
.btn:hover{ background: rgba(0,255,58,.22); }

.row{ display:flex; gap:10px; flex-wrap:wrap; }
.badge{ padding:6px 10px; border-radius:999px; border:1px solid rgba(0,255,58,.22); background: rgba(0,255,58,.08); font-size:12px; }

@media (max-width: 720px){
  .disc{
    width: calc(var(--disc-mobile-ratio) * 100vw);
    max-width: 320px;
  }
  .disc-main{ font-size: 54px; }
  .topbar{ padding: 10px 12px; }
}

@keyframes breath{
  0%,100%{ transform: scale(0.98); box-shadow: 0 0 0 1px rgba(0,255,58,.18) inset, 0 0 70px rgba(0,255,58,.18); }
  50%{ transform: scale(1.02); box-shadow: 0 0 0 1px rgba(0,255,58,.22) inset, 0 0 120px rgba(0,255,58,.32); }
}
@keyframes spin{
  from{ transform: rotate(0deg); }
  to{ transform: rotate(360deg); }
}
EOF

  cat > "${PUBLIC}/app.js" <<'EOF'
/* CSS Studio front-end — panels + i18n + lyric builder + audio reactive */
const $ = (s)=>document.querySelector(s);
const el = (tag, cls)=>{ const e=document.createElement(tag); if(cls) e.className=cls; return e; };

let state = {
  me:null,
  settings:null,
  providers:null,
  loggedIn:false,
  lang:"en",
  langAll: [],
  audio: { ctx:null, analyser:null, data:null, level:0, playing:false, progress:0, timer:null }
};

const TOP_LANGS = ["en","zh","es","fr","de","ja","ko","pt","ru","ar"];
const ALL_LANGS = [
  ["en","English"],["zh","中文"],["es","Español"],["fr","Français"],["de","Deutsch"],
  ["ja","日本語"],["ko","한국어"],["pt","Português"],["ru","Русский"],["ar","العربية"],
  ["it","Italiano"],["nl","Nederlands"],["sv","Svenska"],["no","Norsk"],["da","Dansk"],
  ["fi","Suomi"],["pl","Polski"],["tr","Türkçe"],["hi","हिन्दी"],["bn","বাংলা"],
  ["vi","Tiếng Việt"],["th","ไทย"],["id","Bahasa Indonesia"],["ms","Bahasa Melayu"],["uk","Українська"],
  ["he","עברית"],["fa","فارسی"],["ur","اردو"],["ta","தமிழ்"],["te","తెలుగు"],
  ["mr","मराठी"],["gu","ગુજરાતી"],["pa","ਪੰਜਾਬੀ"],["sw","Kiswahili"],["am","አማርኛ"],
  ["zu","isiZulu"],["ro","Română"],["hu","Magyar"],["cs","Čeština"],["el","Ελληνικά"],
  ["sr","Српски"],["bg","Български"],["sk","Slovenčina"],["sl","Slovenščina"],["hr","Hrvatski"],
  ["ca","Català"],["eu","Euskara"],["gl","Galego"],["is","Íslenska"],["et","Eesti"],
  ["lv","Latviešu"],["lt","Lietuvių"],["fil","Filipino"],["km","ខ្មែរ"],["lo","ລາວ"],
  ["my","မြန်မာ"],["ne","नेपाली"],["si","සිංහල"],["kk","Қазақша"],["uz","Oʻzbek"],
  ["az","Azərbaycanca"],["ka","ქართული"],["hy","Հայերեն"],["mn","Монгол"],["sq","Shqip"]
];
state.langAll = ALL_LANGS.map(x=>({code:x[0], name:x[1]}));

const I18N = {
  en:{
    menu:"Menu", login:"Login", logout:"Logout",
    lyric:"Lyric Builder", settings:"Settings", integrations:"Integrations",
    subscribe:"Subscribe", feedback:"Feedback",
    works:"Works", feed:"For You / Feed", listen:"Listen / Audio", watch:"Watch / Video",
    advanced:"Advanced Settings",
    copy:"Copy", export:"Export", generate:"Generate",
    msg:"Message", email:"Email",
    startMic:"Start Mic", stopMic:"Stop Mic", capture:"Capture",
    captureSec:"Capture Seconds", title:"Title", style:"Style",
    tpl:"Template", du10:"Jing Classic (10-part sacred lyric)"
  },
  zh:{
    menu:"菜单", login:"登录", logout:"退出",
    lyric:"歌词工坊", settings:"设置", integrations:"接口扩展",
    subscribe:"订阅", feedback:"反馈",
    works:"作品中心", feed:"为你推荐 / Feed", listen:"听 / 音频", watch:"看 / 视频",
    advanced:"高级设置",
    copy:"复制", export:"导出", generate:"生成",
    msg:"内容", email:"邮箱",
    startMic:"开启麦克风", stopMic:"关闭麦克风", capture:"截取",
    captureSec:"截取秒数", title:"标题", style:"风格",
    tpl:"模板", du10:"京典十节圣诗"
  }
};

function t(k){
  const lang = state.lang in I18N ? state.lang : "en";
  return (I18N[lang] && I18N[lang][k]) || (I18N.en[k]) || k;
}

async function api(path, opts={}){
  const res = await fetch(path, { credentials:"include", ...opts });
  const ct = (res.headers.get("content-type")||"").toLowerCase();
  const txt = await res.text();
  let json = null;
  if (ct.includes("application/json")) { try{ json = JSON.parse(txt); }catch(e){} }
  return { ok: res.ok, status: res.status, txt, json };
}

function showTopbar(yes){ $("#topbar").classList.toggle("hidden", !yes); }
function showPanel(yes){ $("#panelHost").classList.toggle("hidden", !yes); }

function closeMenus(){
  $("#menu").classList.add("hidden");
  $("#langMenu").classList.add("hidden");
}
function setMenuLabel(){
  $("#menuBtn").textContent = t("menu");
  $("#langBtn").textContent = (state.lang||"en").toUpperCase();
}
function autoShowMenuLoggedOut(){
  if (state.loggedIn) return;
  showTopbar(true);
  const secs = (state.settings && state.settings.visuals && state.settings.visuals.menuAutoHideSecondsLoggedOut) || 5;
  clearTimeout(autoShowMenuLoggedOut._t);
  autoShowMenuLoggedOut._t = setTimeout(()=>{ showTopbar(false); closeMenus(); }, secs*1000);
}

function makeMenu(){
  const m = $("#menu");
  m.innerHTML = "";

  const add = (label, sub, onClick)=>{
    const it = el("div","item");
    const left = el("div","");
    const a = el("div",""); a.textContent = label;
    const b = el("div","sub"); b.textContent = sub||"";
    left.appendChild(a); left.appendChild(b);
    it.appendChild(left);
    it.addEventListener("click", ()=>{
      closeMenus();
      onClick && onClick();
    });
    m.appendChild(it);
  };
  const sep = ()=>{ const s=el("div","sep"); m.appendChild(s); };

  // Auth providers (always visible)
  add("Google","OAuth", ()=> location.href="/api/auth/google");
  add("GitHub","OAuth", ()=> location.href="/api/auth/github");
  add("Facebook","OAuth", ()=> location.href="/api/auth/facebook");
  add("WeChat","QR / OAuth", ()=> location.href="/api/auth/wechat");
  sep();

  if (!state.loggedIn){
    add(t("lyric"), "JingDu 10 & more", ()=> openLyricBuilder());
    add(t("settings"), "Your UI parameters", ()=> openSettings(false));
    add(t("integrations"), "Providers & templates", ()=> openIntegrations());
    add(t("subscribe"), "Get updates", ()=> openSubscribe());
    add(t("feedback"), "Tell us anything", ()=> openFeedback());
    return;
  }

  // Logged in: show ALL panels
  add(t("works"), "Your creations center", ()=> openWorks());
  add(t("feed"), "For you stream", ()=> openFeed());
  add(t("listen"), "Audio reactive disc", ()=> openListen());
  add(t("watch"), "Video reactive disc", ()=> openWatch());
  sep();
  add(t("lyric"), "Jing Classic 10-part", ()=> openLyricBuilder());
  add(t("settings"), "Your UI parameters", ()=> openSettings(false));
  add(t("advanced"), "Everything is parameterized", ()=> openSettings(true));
  add(t("integrations"), "Providers & templates", ()=> openIntegrations());
  add(t("subscribe"), "Get updates", ()=> openSubscribe());
  add(t("feedback"), "Tell us anything", ()=> openFeedback());
  sep();
  add(t("logout"), "Clear session", async ()=> { await api("/api/logout"); await boot(); });
}

function makeLangMenu(){
  const m = $("#langMenu");
  m.innerHTML = "";

  const addLang = (code, name)=>{
    const it = el("div","item");
    const left = el("div","");
    const a = el("div",""); a.textContent = `${name}`;
    const b = el("div","sub"); b.textContent = code.toUpperCase();
    left.appendChild(a); left.appendChild(b);
    it.appendChild(left);
    it.addEventListener("click", async ()=>{
      closeMenus();
      state.lang = code;
      setMenuLabel();
      await persistLang();
      renderFromState();
      autoShowMenuLoggedOut();
    });
    m.appendChild(it);
  };

  // top 10
  TOP_LANGS.forEach(code=>{
    const obj = state.langAll.find(x=>x.code===code);
    if (obj) addLang(obj.code, obj.name);
  });

  const more = el("div","item");
  const left = el("div","");
  left.innerHTML = `<div>More…</div><div class="sub">${state.langAll.length} languages</div>`;
  more.appendChild(left);
  more.addEventListener("click", ()=>{
    m.innerHTML = "";
    state.langAll.forEach(x=>addLang(x.code, x.name));
  });
  m.appendChild(el("div","sep"));
  m.appendChild(more);
}

async function persistLang(){
  // save in settings via backend
  if (!state.settings) return;
  const next = JSON.parse(JSON.stringify(state.settings));
  next.uiLanguage = state.lang;
  await api("/api/settings", { method:"POST", headers:{ "content-type":"application/json" }, body: JSON.stringify(next) });
}

function renderFromState(){
  setMenuLabel();

  const s = state.settings || {};
  const site = s.site || {};
  $("#logoMain").textContent = site.logoMainText || "CSS";
  $("#logoSub").textContent  = site.logoSubText || "STUDIO";
  $("#tagline").textContent  = site.tagline || "Say “CSS”, witness the miracle.";
  document.documentElement.style.setProperty("--accent", site.accentColor || "#00ff3a");

  const v = s.visuals || {};
  if (typeof v.discSizeDesktopRatio === "number") document.documentElement.style.setProperty("--disc-desktop-ratio", String(v.discSizeDesktopRatio));
  if (typeof v.discSizeMobileRatio === "number") document.documentElement.style.setProperty("--disc-mobile-ratio", String(v.discSizeMobileRatio));
  if (typeof v.aura === "number") document.documentElement.style.setProperty("--aura", `${v.aura}px`);
  if (typeof v.breathSeconds === "number") document.documentElement.style.setProperty("--breath", `${v.breathSeconds}s`);

  $("#disc").classList.toggle("logged-in", !!state.loggedIn);

  // Topbar behavior:
  if (state.loggedIn){
    showTopbar(true); // keep visible
  } else {
    showTopbar(false);
  }

  makeMenu();
  makeLangMenu();
}

async function boot(){
  closeMenus();
  showPanel(false);

  const me = await api("/api/me");
  if (!me.ok || !me.json) {
    // still show minimal
    state.loggedIn = false;
    state.me = null;
    state.settings = null;
    state.lang = "en";
    renderFromState();
    return;
  }

  state.me = me.json;
  state.loggedIn = !!me.json.loggedIn;
  state.settings = me.json.settings || null;
  state.lang = (me.json.settings && me.json.settings.uiLanguage) ? me.json.settings.uiLanguage : "en";

  renderFromState();

  // Logged-out: click anywhere to show topbar for N seconds
  document.body.onclick = (e)=>{
    if (!state.loggedIn){
      autoShowMenuLoggedOut();
    }
  };

  // If logged out, allow quick show
  if (!state.loggedIn){
    autoShowMenuLoggedOut();
  }
}

function openPanel(title, bodyEl){
  $("#panelTitle").textContent = title;
  const host = $("#panelBody");
  host.innerHTML = "";
  host.appendChild(bodyEl);
  showPanel(true);
}

// ---------------- Panels ----------------
function openWorks(){
  const b = el("div","");
  b.innerHTML = `
    <div class="row">
      <span class="badge">Works Center</span>
      <span class="badge">Drafts</span>
      <span class="badge">Published</span>
      <span class="badge">Collections</span>
    </div>
    <p style="opacity:.75">This is your creations hub. (Fully parameterized, expandable.)</p>
    <p style="opacity:.75">Next: connect Suno API / Sora / asset library.</p>
  `;
  openPanel(t("works"), b);
}
function openFeed(){
  const b = el("div","");
  b.innerHTML = `
    <div class="row"><span class="badge">For You</span><span class="badge">Trending</span><span class="badge">My Circle</span></div>
    <p style="opacity:.75">A future multimodal feed. (Placeholder with real layout; not blocking.)</p>
  `;
  openPanel(t("feed"), b);
}

function ensureAudio(){
  if (state.audio.ctx) return;
  const ctx = new (window.AudioContext || window.webkitAudioContext)();
  const analyser = ctx.createAnalyser();
  analyser.fftSize = ((state.settings && state.settings.audio && state.settings.audio.fftSize) || 1024);
  const data = new Uint8Array(analyser.frequencyBinCount);
  state.audio.ctx = ctx;
  state.audio.analyser = analyser;
  state.audio.data = data;
}
async function startMic(){
  ensureAudio();
  const stream = await navigator.mediaDevices.getUserMedia({ audio:true });
  const src = state.audio.ctx.createMediaStreamSource(stream);
  src.connect(state.audio.analyser);
  state.audio.stream = stream;
}
function stopMic(){
  if (state.audio.stream){
    state.audio.stream.getTracks().forEach(t=>t.stop());
    state.audio.stream = null;
  }
}
function tickAudioReactive(){
  if (!state.audio.analyser) return;
  state.audio.analyser.getByteFrequencyData(state.audio.data);
  let sum = 0;
  for (let i=0;i<state.audio.data.length;i++) sum += state.audio.data[i];
  const avg = sum / state.audio.data.length / 255;
  const sens = ((state.settings && state.settings.audio && state.settings.audio.sensitivity) || 1.0);
  state.audio.level = Math.min(1, avg * sens * 2.2);

  // aura pulse
  const aura = $("#aura");
  aura.style.opacity = String(0.55 + state.audio.level * 0.65);

  requestAnimationFrame(tickAudioReactive);
}

function openListen(){
  const b = el("div","");
  const cover = el("div","");
  cover.style.cssText = `
    height:180px;border-radius:14px;
    background: radial-gradient(circle at 50% 45%, rgba(0,255,58,.22), rgba(0,0,0,.65) 62%);
    border:1px solid rgba(0,255,58,.16);
    display:flex;align-items:center;justify-content:center;
    margin-bottom:12px;
  `;
  const disc = el("div","");
  disc.textContent = "💿";
  disc.style.cssText = `font-size:64px; filter: drop-shadow(0 0 18px rgba(0,255,58,.45));`;
  cover.appendChild(disc);

  const controls = el("div","");
  controls.className="row";
  const btnMic = el("button","btn"); btnMic.textContent = t("startMic");
  const btnStop = el("button","btn"); btnStop.textContent = t("stopMic");
  btnMic.onclick = async ()=>{
    try{
      await startMic();
      tickAudioReactive();
      btnMic.textContent = "Mic On";
    }catch(e){
      alert("Mic permission needed.");
    }
  };
  btnStop.onclick = ()=>{
    stopMic();
    btnMic.textContent = t("startMic");
  };

  controls.appendChild(btnMic);
  controls.appendChild(btnStop);

  const p = el("p","");
  p.style.opacity=".75";
  p.textContent = "Listen panel: background & cover share the same style; aura reacts to sound. Progress ring hook reserved.";

  b.appendChild(cover);
  b.appendChild(controls);
  b.appendChild(p);
  openPanel(t("listen"), b);
}
function openWatch(){
  const b = el("div","");
  b.innerHTML = `
    <div class="row"><span class="badge">Video</span><span class="badge">Reactive Aura</span></div>
    <p style="opacity:.75">Watch panel mirrors Listen panel architecture. (Video integration placeholder.)</p>
  `;
  openPanel(t("watch"), b);
}

function openIntegrations(){
  const b = el("div","");
  b.innerHTML = `
    <div class="row"><span class="badge">Providers</span><span class="badge">Templates</span><span class="badge">Extensible</span></div>
    <p style="opacity:.75">Social providers: Google / GitHub / Facebook / WeChat. Future: add more providers via this panel.</p>
    <p style="opacity:.75">Lyric templates: Jing Classic 10-part, and future templates can be plugged in.</p>
  `;
  openPanel(t("integrations"), b);
}

function openSubscribe(){
  const b = el("div","");
  const form = el("div","");
  form.innerHTML = `
    <div class="kv"><div>${t("email")}</div><div><input id="subEmail" placeholder="you@example.com"/></div></div>
    <div class="kv"><div>Language</div><div><input id="subLang" value="${(state.lang||"en")}"/></div></div>
    <div class="row"><button class="btn" id="subBtn">${t("subscribe")}</button></div>
    <p style="opacity:.75">We store email + lang in database. (No external email sending yet.)</p>
  `;
  b.appendChild(form);
  form.querySelector("#subBtn").onclick = async ()=>{
    const email = form.querySelector("#subEmail").value.trim();
    const lang = form.querySelector("#subLang").value.trim();
    const r = await api("/api/subscribe", { method:"POST", headers:{ "content-type":"application/json" }, body: JSON.stringify({ email, lang }) });
    if (r.ok && r.json && r.json.ok) alert("Subscribed ✅");
    else alert("Subscribe failed");
  };
  openPanel(t("subscribe"), b);
}

function openFeedback(){
  const b = el("div","");
  const box = el("div","");
  box.innerHTML = `
    <div class="kv"><div>${t("msg")}</div><div><textarea id="fbMsg" placeholder="Tell us anything..."></textarea></div></div>
    <div class="row"><button class="btn" id="fbBtn">${t("feedback")}</button></div>
  `;
  b.appendChild(box);
  box.querySelector("#fbBtn").onclick = async ()=>{
    const message = box.querySelector("#fbMsg").value.trim();
    const r = await api("/api/feedback", { method:"POST", headers:{ "content-type":"application/json" }, body: JSON.stringify({ message }) });
    if (r.ok && r.json && r.json.ok) alert("Sent ✅");
    else alert("Send failed");
  };
  openPanel(t("feedback"), b);
}

function openSettings(advanced){
  const s = state.settings || {};
  const b = el("div","");
  const next = JSON.parse(JSON.stringify(s || {}));

  const makeInput = (label, val, onChange)=>{
    const row = el("div","kv");
    const l = el("div",""); l.textContent = label;
    const r = el("div","");
    const inp = el("input","");
    inp.value = val == null ? "" : String(val);
    inp.oninput = ()=> onChange(inp.value);
    r.appendChild(inp);
    row.appendChild(l); row.appendChild(r);
    return row;
  };

  const makeNum = (label, val, onChange)=>{
    const row = el("div","kv");
    const l = el("div",""); l.textContent = label;
    const r = el("div","");
    const inp = el("input","");
    inp.type="number";
    inp.step="0.01";
    inp.value = val == null ? "" : String(val);
    inp.oninput = ()=> onChange(Number(inp.value));
    r.appendChild(inp);
    row.appendChild(l); row.appendChild(r);
    return row;
  };

  if (!next.site) next.site = {};
  if (!next.visuals) next.visuals = {};
  if (!next.audio) next.audio = {};
  if (!next.advanced) next.advanced = {};
  if (!next.advanced.enableProviders) next.advanced.enableProviders = {};

  b.appendChild(makeInput("Brand Name", next.site.brandName, v=>next.site.brandName=v));
  b.appendChild(makeInput("Tagline", next.site.tagline, v=>next.site.tagline=v));
  b.appendChild(makeInput("Wake Word", next.site.wakeWord, v=>next.site.wakeWord=v));
  b.appendChild(makeInput("Accent Color", next.site.accentColor, v=>next.site.accentColor=v));

  b.appendChild(makeNum("Desktop Disc Ratio (1/5=0.20)", next.visuals.discSizeDesktopRatio, v=>next.visuals.discSizeDesktopRatio=v));
  b.appendChild(makeNum("Mobile Disc Ratio (1/3=0.33)", next.visuals.discSizeMobileRatio, v=>next.visuals.discSizeMobileRatio=v));
  b.appendChild(makeNum("Aura Blur (px)", next.visuals.aura, v=>next.visuals.aura=v));
  b.appendChild(makeNum("Breath Seconds", next.visuals.breathSeconds, v=>next.visuals.breathSeconds=v));

  if (advanced){
    b.appendChild(el("div","sep"));
    b.appendChild(makeNum("Audio Sensitivity", next.audio.sensitivity, v=>next.audio.sensitivity=v));
    b.appendChild(makeNum("FFT Size", next.audio.fftSize, v=>next.audio.fftSize=v));
    b.appendChild(makeNum("Logged-out menu auto-hide (sec)", next.visuals.menuAutoHideSecondsLoggedOut, v=>next.visuals.menuAutoHideSecondsLoggedOut=v));
  }

  const actions = el("div","row");
  const save = el("button","btn"); save.textContent="Save";
  save.onclick = async ()=>{
    const r = await api("/api/settings", { method:"POST", headers:{ "content-type":"application/json" }, body: JSON.stringify(next) });
    if (r.ok && r.json && r.json.ok){
      state.settings = r.json.settings;
      state.lang = (state.settings && state.settings.uiLanguage) ? state.settings.uiLanguage : state.lang;
      renderFromState();
      alert("Saved ✅");
    } else alert("Save failed");
  };
  actions.appendChild(save);
  b.appendChild(actions);

  openPanel(advanced ? t("advanced") : t("settings"), b);
}

function du10Template({title, style}){
  const parts = ["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"];
  const lines = [];
  lines.push(`# ${title || "Untitled"}`);
  lines.push(`Style: ${style || "Mythic / Futuristic / Sacred"}`);
  lines.push("");
  parts.forEach((p,i)=>{
    lines.push(`## ${p}`);
    lines.push(`[English narration x4 lines + 1 incantation response line]`);
    lines.push(`1) ...`);
    lines.push(`2) ...`);
    lines.push(`3) ...`);
    lines.push(`4) ...`);
    lines.push(`Incantation: ...`);
    lines.push("");
  });
  return lines.join("\n");
}

function openLyricBuilder(){
  const b = el("div","");

  const tplRow = el("div","kv");
  tplRow.innerHTML = `<div>${t("tpl")}</div><div><select id="tplSel"><option value="du10">${t("du10")}</option></select></div>`;

  const titleRow = el("div","kv");
  titleRow.innerHTML = `<div>${t("title")}</div><div><input id="lyTitle" placeholder="Song / Opera Title"/></div>`;

  const styleRow = el("div","kv");
  styleRow.innerHTML = `<div>${t("style")}</div><div><input id="lyStyle" placeholder="Style / instrumentation / vocal"/></div>`;

  const capRow = el("div","kv");
  capRow.innerHTML = `<div>${t("captureSec")}</div><div><select id="capSec"></select></div>`;

  const capSel = capRow.querySelector("#capSec");
  const opts = (state.settings && state.settings.audio && state.settings.audio.captureSecondsOptions) || [3,6,10,15];
  opts.forEach(v=>{
    const o=document.createElement("option"); o.value=String(v); o.textContent=`${v}s`; capSel.appendChild(o);
  });
  capSel.value = String((state.settings && state.settings.audio && state.settings.audio.defaultCaptureSeconds) || 6);

  const actions = el("div","row");
  const gen = el("button","btn"); gen.textContent = t("generate");
  const copy = el("button","btn"); copy.textContent = t("copy");
  const exp = el("button","btn"); exp.textContent = t("export");
  const mic = el("button","btn"); mic.textContent = t("startMic");
  const micStop = el("button","btn"); micStop.textContent = t("stopMic");

  const out = el("textarea","");
  out.placeholder = "Generated lyrics will appear here…";

  mic.onclick = async ()=>{
    try{
      await startMic();
      tickAudioReactive();
      mic.textContent="Mic On";
    }catch(e){
      alert("Mic permission needed.");
    }
  };
  micStop.onclick = ()=>{ stopMic(); mic.textContent=t("startMic"); };

  gen.onclick = ()=>{
    const title = titleRow.querySelector("#lyTitle").value.trim() || "Untitled";
    const style = styleRow.querySelector("#lyStyle").value.trim() || "Mythic / Futuristic / Sacred";
    out.value = du10Template({ title, style });
  };
  copy.onclick = async ()=>{
    await navigator.clipboard.writeText(out.value || "");
    alert("Copied ✅");
  };
  exp.onclick = ()=>{
    const blob = new Blob([out.value||""], {type:"text/plain"});
    const a = document.createElement("a");
    a.href = URL.createObjectURL(blob);
    a.download = "cssstudio_lyrics.txt";
    a.click();
    setTimeout(()=>URL.revokeObjectURL(a.href), 500);
  };

  actions.appendChild(gen);
  actions.appendChild(copy);
  actions.appendChild(exp);
  actions.appendChild(mic);
  actions.appendChild(micStop);

  b.appendChild(tplRow);
  b.appendChild(titleRow);
  b.appendChild(styleRow);
  b.appendChild(capRow);
  b.appendChild(actions);
  b.appendChild(out);

  openPanel(t("lyric"), b);
}

// ---------------- events ----------------
$("#menuBtn").addEventListener("click", (e)=>{
  e.stopPropagation();
  $("#menu").classList.toggle("hidden");
  $("#langMenu").classList.add("hidden");
});
$("#langBtn").addEventListener("click", (e)=>{
  e.stopPropagation();
  $("#langMenu").classList.toggle("hidden");
  $("#menu").classList.add("hidden");
});
document.addEventListener("click", ()=>{
  closeMenus();
});

// Wake word: basic Web Speech API (best-effort) — will not break if unsupported.
async function tryWakeWord(){
  const wake = (state.settings && state.settings.site && state.settings.site.wakeWord) ? String(state.settings.site.wakeWord) : "CSS";
  const SpeechRecognition = window.SpeechRecognition || window.webkitSpeechRecognition;
  if (!SpeechRecognition) return;
  const rec = new SpeechRecognition();
  rec.continuous = true;
  rec.interimResults = true;
  rec.lang = (state.lang === "zh") ? "zh-CN" : "en-US";
  rec.onresult = (ev)=>{
    for (let i=ev.resultIndex;i<ev.results.length;i++){
      const txt = (ev.results[i][0] && ev.results[i][0].transcript) ? ev.results[i][0].transcript : "";
      if (txt && txt.toLowerCase().includes(wake.toLowerCase())){
        // show topbar & open lyric builder as "auto generate"
        showTopbar(true);
        openLyricBuilder();
        $("#disc").classList.add("logged-in");
      }
    }
  };
  rec.onerror = ()=>{};
  try{ rec.start(); }catch(e){}
}

boot().then(()=> tryWakeWord());
EOF

  chown -R www-data:www-data "${PUBLIC}"
  chmod -R 644 "${PUBLIC}"/*.css "${PUBLIC}"/*.js "${PUBLIC}"/*.html 2>/dev/null || true
}

write_systemd(){
  log "Writing systemd unit: ${SYSTEMD_UNIT}"
  cat > "${SYSTEMD_UNIT}" <<EOF
[Unit]
Description=CSS Studio (${DOMAIN})
After=network.target

[Service]
Type=simple
User=www-data
Group=www-data
WorkingDirectory=${WEB}
EnvironmentFile=${ENV_FILE}

# Pre: kill anything on :3000
ExecStartPre=/bin/sh -lc 'pids="\$(/usr/sbin/ss -lptn "sport = :3000" 2>/dev/null | sed -n "s/.*pid=\\([0-9]\\+\\).*/\\1/p" | sort -u)"; if [ -n "\$pids" ]; then echo "[cssstudio] killing pids on :3000 => \$pids"; kill -TERM \$pids 2>/dev/null || true; sleep 1; kill -KILL \$pids 2>/dev/null || true; fi'

# Pre: env sanity
ExecStartPre=/bin/sh -lc 'echo "[cssstudio] env sanity:"; \
  test -f ${ENV_FILE} || (echo "[cssstudio] MISSING ${ENV_FILE}" && exit 1); \
  . ${ENV_FILE}; \
  echo "  PORT=\${PORT:-3000}"; \
  echo "  CSS_WECHAT_MODE=\${CSS_WECHAT_MODE:-qrconnect}"; \
  echo "  CSS_WECHAT_CLIENT_ID=\${CSS_WECHAT_CLIENT_ID:+set}"; \
  echo "  CSS_WECHAT_CLIENT_SECRET=\${CSS_WECHAT_CLIENT_SECRET:+set}"; \
  echo "  CSS_SESSION_SECRET=\${CSS_SESSION_SECRET:+set}"; \
  true'

ExecStart=/usr/bin/node ${WEB}/server.cjs
Restart=always
RestartSec=2

StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "${APP_NAME}" >/dev/null
}

write_helpers(){
  log "Writing helper commands: cssstudio-start/stop/restart/status/logs"
  cat > /usr/local/bin/cssstudio-start <<'EOF'
#!/usr/bin/env bash
sudo systemctl start cssstudio
sudo systemctl status cssstudio --no-pager -l | sed -n '1,80p'
EOF
  cat > /usr/local/bin/cssstudio-stop <<'EOF'
#!/usr/bin/env bash
sudo systemctl stop cssstudio || true
EOF
  cat > /usr/local/bin/cssstudio-restart <<'EOF'
#!/usr/bin/env bash
sudo systemctl restart cssstudio
sudo systemctl status cssstudio --no-pager -l | sed -n '1,80p'
EOF
  cat > /usr/local/bin/cssstudio-status <<'EOF'
#!/usr/bin/env bash
sudo systemctl status cssstudio --no-pager -l
EOF
  cat > /usr/local/bin/cssstudio-logs <<'EOF'
#!/usr/bin/env bash
sudo journalctl -u cssstudio -n 200 --no-pager
EOF
  chmod +x /usr/local/bin/cssstudio-*
}

write_ssl_or_selfsigned(){
  # We must ensure nginx listens on 443 (your curl showed connection refused).
  # If Let's Encrypt exists, use it; otherwise create self-signed so 443 is at least up.
  local le_dir="/etc/letsencrypt/live/${DOMAIN}"
  local ssl_dir="/etc/ssl/cssstudio"
  mkdir -p "${ssl_dir}"

  if [ -f "${le_dir}/fullchain.pem" ] && [ -f "${le_dir}/privkey.pem" ]; then
    log "Using existing Let's Encrypt cert for ${DOMAIN}"
    echo "ssl_certificate ${le_dir}/fullchain.pem;" > "${ssl_dir}/ssl.conf"
    echo "ssl_certificate_key ${le_dir}/privkey.pem;" >> "${ssl_dir}/ssl.conf"
    return
  fi

  log "No Let's Encrypt cert found; generating self-signed to enable 443 listener ..."
  if [ ! -f "${ssl_dir}/selfsigned.crt" ] || [ ! -f "${ssl_dir}/selfsigned.key" ]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
      -subj "/CN=${DOMAIN}" \
      -keyout "${ssl_dir}/selfsigned.key" \
      -out "${ssl_dir}/selfsigned.crt" >/dev/null 2>&1 || true
  fi
  cat > "${ssl_dir}/ssl.conf" <<EOF
ssl_certificate ${ssl_dir}/selfsigned.crt;
ssl_certificate_key ${ssl_dir}/selfsigned.key;
EOF
}

write_nginx(){
  log "Writing nginx site: ${NGINX_SITE}"
  write_ssl_or_selfsigned
  cat > "${NGINX_SITE}" <<EOF
server {
  listen 80;
  server_name ${DOMAIN} www.${DOMAIN};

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
  server_name ${DOMAIN} www.${DOMAIN};

  include /etc/ssl/cssstudio/ssl.conf;

  location / {
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;

    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;

    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
  }
}
EOF

  ln -sf "${NGINX_SITE}" "${NGINX_LINK}"
  nginx -t
  systemctl reload nginx
}

final_start(){
  log "Starting service ..."
  systemctl start "${APP_NAME}" || true
  sleep 0.6 || true
  systemctl status "${APP_NAME}" --no-pager -l | sed -n '1,120p' || true

  log "Quick checks:"
  curl -sS http://127.0.0.1:3000/api/health | cat || true
  echo
  curl -sS http://127.0.0.1/api/health | cat || true
  echo
  log "Open: https://${DOMAIN}/app/"
}

main(){
  need_root
  stop_service_first
  ensure_pkgs
  ensure_dirs
  write_env_stub
  write_web_package_json
  install_deps_and_selfcheck
  write_server_cjs
  write_frontend
  write_systemd
  write_helpers
  write_nginx
  final_start
  log "DONE."
}

main "$@"