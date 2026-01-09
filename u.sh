#!/usr/bin/env bash
set -euo pipefail

APP_NAME="cssstudio"
DOMAIN="cssstudio.app"
BASE_DIR="/var/www/cssstudio"
WEB="${BASE_DIR}/web"
PUBLIC="${BASE_DIR}/public"
DATA="${BASE_DIR}/data"
GEN_DIR="${PUBLIC}/gen"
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
  # RULE: always stop first via cssstudio-stop if exists; otherwise systemctl stop
  if command -v cssstudio-stop >/dev/null 2>&1; then
    log "Stopping via cssstudio-stop ..."
    cssstudio-stop || true
  else
    log "Stopping systemd service ${APP_NAME} ..."
    systemctl stop "${APP_NAME}" 2>/dev/null || true
  fi
}

apt_self_heal(){
  log "APT self-heal (fix held/broken packages) ..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null || true
  apt-get -f install -y >/dev/null || true
  dpkg --configure -a >/dev/null || true
  apt-get clean >/dev/null || true
  rm -rf /var/lib/apt/lists/* || true
  apt-get update -y >/dev/null || true
}

install_nodesource_node20(){
  log "Installing Node.js 20 via NodeSource ..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y --no-install-recommends ca-certificates curl gnupg >/dev/null
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
  local codename=""
  codename="$(. /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-}")"
  if [ -z "${codename}" ]; then codename="$(lsb_release -cs 2>/dev/null || true)"; fi
  [ -n "${codename}" ] || die "Cannot detect Ubuntu codename"
  cat > /etc/apt/sources.list.d/nodesource.list <<EOF
deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_20.x ${codename} main
deb-src [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_20.x ${codename} main
EOF
  apt_self_heal
  apt-get install -y nodejs >/dev/null
  node -v
  npm -v
}

ensure_pkgs(){
  log "Installing system packages ..."
  export DEBIAN_FRONTEND=noninteractive
  apt_self_heal

  apt-get install -y --no-install-recommends nginx sqlite3 openssl git ca-certificates curl >/dev/null || {
    log "apt install failed; retry after repair ..."
    apt_self_heal
    apt-get install -y --no-install-recommends nginx sqlite3 openssl git ca-certificates curl >/dev/null
  }

  if ! command -v node >/dev/null 2>&1; then
    install_nodesource_node20
  else
    if ! node -e 'process.exit(((process.versions.node.split(".")[0]|0) >= 20) ? 0 : 1)' >/dev/null 2>&1; then
      log "Node < 20 detected; upgrading ..."
      install_nodesource_node20
    fi
  fi

  if ! command -v npm >/dev/null 2>&1; then
    log "npm missing; reinstall nodejs ..."
    install_nodesource_node20
  fi
}

ensure_dirs(){
  log "Ensuring directories ..."
  mkdir -p "${BASE_DIR}" "${WEB}" "${PUBLIC}" "${DATA}" "${ENV_DIR}" "${GEN_DIR}"
  chown -R www-data:www-data "${BASE_DIR}"
  chmod -R 755 "${BASE_DIR}"
  chmod 775 "${DATA}" || true
  chmod 755 "${GEN_DIR}" || true
}

write_env_stub(){
  if [ ! -f "${ENV_FILE}" ]; then
    log "Creating env template: ${ENV_FILE}"
    cat > "${ENV_FILE}" <<EOF
PORT=3000
CSS_BASE_URL=https://${DOMAIN}
CSS_SESSION_SECRET=change-me-please

CSS_GOOGLE_CLIENT_ID=
CSS_GOOGLE_CLIENT_SECRET=
CSS_GITHUB_CLIENT_ID=
CSS_GITHUB_CLIENT_SECRET=
CSS_FACEBOOK_CLIENT_ID=
CSS_FACEBOOK_CLIENT_SECRET=
CSS_WECHAT_CLIENT_ID=
CSS_WECHAT_CLIENT_SECRET=
CSS_WECHAT_MODE=qrconnect

# Optional: enable OpenAI image generation for panels (if set, server can call OpenAI)
# OPENAI_API_KEY=
# OPENAI_IMAGE_MODEL=gpt-image-1

CSS_DEV_INSECURE=0
EOF
    chmod 640 "${ENV_FILE}"
    chown root:www-data "${ENV_FILE}"
  else
    log "Env exists: ${ENV_FILE} (kept as-is)"
  fi
}

write_web_package_json(){
  log "Writing web/package.json ..."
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
  log "Installing node deps ..."
  cd "${WEB}" || die "cd ${WEB} failed"
  rm -rf node_modules package-lock.json 2>/dev/null || true
  npm cache verify >/dev/null 2>&1 || true
  npm install --omit=dev || {
    log "npm install failed; clearing cache and retry ..."
    npm cache clean --force >/dev/null 2>&1 || true
    rm -rf node_modules package-lock.json 2>/dev/null || true
    npm install --omit=dev
  }
  node -e "require('node-fetch'); require('express'); require('sqlite3'); require('cookie-parser'); console.log('deps ok')" \
    || die "deps missing after install"
  chown -R www-data:www-data "${WEB}/node_modules" "${WEB}/package-lock.json" 2>/dev/null || true
}

write_server_cjs(){
  log "Writing web/server.cjs ..."
  cat > "${WEB}/server.cjs" <<'EOF'
const path = require("path");
const fs = require("fs");
const crypto = require("crypto");
const express = require("express");
const cookieParser = require("cookie-parser");
const fetch = require("node-fetch");
const sqlite3 = require("sqlite3").verbose();

const PORT = process.env.PORT ? Number(process.env.PORT) : 3000;
const BASE_URL = (process.env.CSS_BASE_URL || "").trim();
const SESSION_SECRET = (process.env.CSS_SESSION_SECRET || "change-me").trim();
const DEV_INSECURE = String(process.env.CSS_DEV_INSECURE || "0") === "1";

const OPENAI_API_KEY = (process.env.OPENAI_API_KEY || "").trim();
const OPENAI_IMAGE_MODEL = (process.env.OPENAI_IMAGE_MODEL || "gpt-image-1").trim();

const ROOT_DIR = path.join(__dirname, "..");
const PUBLIC_DIR = path.join(ROOT_DIR, "public");
const GEN_DIR = path.join(PUBLIC_DIR, "gen");
const DATA_DIR = path.join(ROOT_DIR, "data");
const DB_PATH = path.join(DATA_DIR, "cssstudio.sqlite");

const app = express();
app.disable("x-powered-by");
app.set("trust proxy", 1);

// tolerant body parsing (prevents noisy JSON errors)
app.use(express.text({ type: "*/*", limit: "4mb" }));
app.use((req, res, next) => {
  const ct = (req.headers["content-type"] || "").toLowerCase();
  if (ct.includes("application/json")) {
    try { req.body = req.body ? JSON.parse(req.body) : {}; }
    catch { return res.status(400).json({ ok:false, error:"INVALID_JSON" }); }
  } else if (ct.includes("application/x-www-form-urlencoded")) {
    req.body = Object.fromEntries(new URLSearchParams(String(req.body || "")));
  }
  next();
});
app.use(cookieParser());

// sqlite
if (!fs.existsSync(DATA_DIR)) fs.mkdirSync(DATA_DIR, { recursive:true });
if (!fs.existsSync(GEN_DIR)) fs.mkdirSync(GEN_DIR, { recursive:true });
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

  db.run(`CREATE TABLE IF NOT EXISTS assets(
    id TEXT PRIMARY KEY,
    user_id TEXT,
    kind TEXT NOT NULL,
    prompt TEXT NOT NULL,
    filename TEXT NOT NULL,
    created_at INTEGER NOT NULL
  )`);
});

function now(){ return Date.now(); }
function rid(n=16){ return crypto.randomBytes(n).toString("hex"); }
function sha(s){ return crypto.createHash("sha256").update(String(s)).digest("hex"); }

function cookieOpts(){
  const secure = DEV_INSECURE ? false : true;
  return { httpOnly:true, secure, sameSite:"Lax", path:"/" };
}
function getBaseUrl(req){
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
function requireUser(req, res, cb){
  const sid = sessionFromReq(req);
  if (!sid) return cb(null, null);
  db.get(
    `SELECT s.user_id, u.name, u.email, u.avatar, u.provider
     FROM sessions s JOIN users u ON u.id=s.user_id
     WHERE s.sid=? AND s.expires_at>?`,
    [sid, now()],
    (e,row)=> cb(e, row ? ({ id:row.user_id, name:row.name, email:row.email, avatar:row.avatar, provider:row.provider }) : null)
  );
}
function upsertUser({provider, provider_id, email, name, avatar}, cb){
  const id = sha(`${provider}:${provider_id}`).slice(0,24);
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
  db.run(`INSERT INTO sessions(sid,user_id,created_at,expires_at) VALUES(?,?,?,?)`, [sid, user_id, t, exp], (err) => cb(err, sid));
}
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
  try { j = JSON.parse(txt); } catch {}
  return { ok:r.ok, status:r.status, text:txt, json:j };
}
async function fetchForm(url, formObj, extraHeaders={}){
  const body = new URLSearchParams(formObj);
  return fetchJson(url, { method:"POST", headers:{ "content-type":"application/x-www-form-urlencoded", ...extraHeaders }, body });
}
function finishLogin(req, res, provider, provider_id, email, name, avatar){
  upsertUser({provider, provider_id, email, name, avatar}, (err, uid)=>{
    if (err) return res.status(500).send("DB user upsert failed");
    createSession(uid, (e, sid)=>{
      if (e) return res.status(500).send("DB session failed");
      setSessionCookie(res, sid);
      res.redirect("/app/?login=ok");
    });
  });
}

const DEFAULT_SETTINGS = {
  uiLanguage: "en",
  site: {
    brandName:"CSS Studio",
    tagline:"Say “CSS”, witness the miracle.",
    wakeWord:"CSS",
    logoMainText:"CSS",
    logoSubText:"STUDIO",
    accentColor:"#00ff3a",
    allowCustomDomain:false
  },
  visuals: {
    discSizeDesktopRatio:0.20,  // desktop 1/5
    discSizeMobileRatio:0.33,   // mobile 1/3
    aura: 26,
    breathSeconds: 2.6,
    swirl: 0.18,
    drift: 0.12,
    bgPreset:"green_mystic",
    menuAutoHideSecondsLoggedOut:5,
    auraSensitivity: 2.4,       // IMPORTANT: make wave huge even for whispers
    auraBoostMax: 52            // extra px added based on amp
  },
  audio: {
    captureSecondsOptions:[3,6,10,15],
    defaultCaptureSeconds:6,
    fftSize:2048,
    sensitivity:2.2,
    autoPromptMicOnHome:true,
    autoPromptMicAfterLogin:true
  },
  advanced: {
    enableExperimentalPanels:true,
    enableProviders:{ google:true, github:true, facebook:true, wechat:true },
    keepTopMenuLoggedIn:true,
    showOnlySelectedLanguageInMenus:true
  }
};

function loadSettings(cb){
  db.get(`SELECT v FROM settings WHERE k='app_settings'`, [], (err, row)=>{
    if (err) return cb(err);
    if (!row) return cb(null, DEFAULT_SETTINGS);
    try { cb(null, { ...DEFAULT_SETTINGS, ...JSON.parse(row.v) }); }
    catch { cb(null, DEFAULT_SETTINGS); }
  });
}
function saveSettings(next, cb){
  const t = now();
  db.run(`INSERT INTO settings(k,v,updated_at) VALUES('app_settings',?,?)
          ON CONFLICT(k) DO UPDATE SET v=excluded.v, updated_at=excluded.updated_at`, [JSON.stringify(next), t], cb);
}

// -------- Assets (image generation) --------
// Strategy:
// - If OPENAI_API_KEY exists -> call OpenAI images API (best).
// - Else -> generate deterministic futuristic SVG (still "generated", no missing file).
function svgFuturistic(kind, seed, accent){
  const s = String(seed || "0").slice(0,12);
  const c = accent || "#00ff3a";
  const bg = kind === "disc" ? "#040b06" : "#020503";
  const a1 = `rgba(0,255,58,0.18)`;
  const a2 = `rgba(0,255,58,0.08)`;
  return `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <defs>
    <radialGradient id="rg" cx="50%" cy="45%" r="70%">
      <stop offset="0%" stop-color="${c}" stop-opacity="0.35"/>
      <stop offset="55%" stop-color="${c}" stop-opacity="0.12"/>
      <stop offset="100%" stop-color="${bg}" stop-opacity="1"/>
    </radialGradient>
    <linearGradient id="lg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="${a1}"/>
      <stop offset="100%" stop-color="${a2}"/>
    </linearGradient>
    <filter id="glow">
      <feGaussianBlur stdDeviation="14" result="b"/>
      <feMerge>
        <feMergeNode in="b"/>
        <feMergeNode in="SourceGraphic"/>
      </feMerge>
    </filter>
  </defs>
  <rect width="1024" height="1024" fill="${bg}"/>
  <circle cx="512" cy="512" r="440" fill="url(#rg)"/>
  <circle cx="512" cy="512" r="420" fill="none" stroke="${c}" stroke-opacity="0.25" stroke-width="2"/>
  <g filter="url(#glow)">
    <circle cx="512" cy="512" r="300" fill="none" stroke="url(#lg)" stroke-width="28"/>
    <path d="M140,560 C260,420 360,660 512,512 C664,364 764,604 884,464" fill="none" stroke="${c}" stroke-opacity="0.16" stroke-width="10"/>
    <path d="M180,400 C340,520 420,360 512,512 C604,664 684,504 844,624" fill="none" stroke="${c}" stroke-opacity="0.12" stroke-width="10"/>
  </g>
  <text x="512" y="980" text-anchor="middle" fill="${c}" fill-opacity="0.25" font-family="ui-sans-serif,system-ui" font-size="18">CSS Studio • ${kind} • ${s}</text>
</svg>`;
}

async function openaiImage(prompt){
  // Minimal call; returns a data URL if successful (kept short; no dependency on OpenAI SDK)
  const body = {
    model: OPENAI_IMAGE_MODEL,
    prompt: String(prompt).slice(0, 800),
    size: "1024x1024"
  };
  const r = await fetch("https://api.openai.com/v1/images/generations", {
    method:"POST",
    headers:{ "content-type":"application/json", "authorization":`Bearer ${OPENAI_API_KEY}` },
    body: JSON.stringify(body)
  });
  const j = await r.json().catch(()=>null);
  if (!r.ok || !j) throw new Error("OpenAI image failed");
  // Prefer b64_json if present
  const item = (j.data && j.data[0]) ? j.data[0] : null;
  if (!item) throw new Error("OpenAI image empty");
  if (item.b64_json) return { type:"b64", data:item.b64_json };
  if (item.url) return { type:"url", data:item.url };
  throw new Error("OpenAI image unknown format");
}

function saveSvgFile(kind, seed, accent){
  const name = `gen_${kind}_${seed}.svg`.replace(/[^a-zA-Z0-9._-]/g,"_");
  const fp = path.join(GEN_DIR, name);
  if (!fs.existsSync(fp)){
    fs.writeFileSync(fp, svgFuturistic(kind, seed, accent), "utf8");
  }
  return `/app/gen/${name}`;
}

async function ensureAsset(user_id, kind, prompt, accent){
  const seed = sha(`${user_id||"anon"}:${kind}:${prompt||""}`).slice(0,16);
  return new Promise((resolve) => {
    db.get(`SELECT filename FROM assets WHERE id=?`, [seed], async (e,row)=>{
      if (!e && row && row.filename) return resolve(row.filename);
      try{
        // If OpenAI key exists, attempt; else fallback
        let filename = "";
        if (OPENAI_API_KEY){
          try{
            const r = await openaiImage(prompt);
            const out = `gen_${kind}_${seed}.png`;
            const fp = path.join(GEN_DIR, out);
            if (!fs.existsSync(fp)){
              if (r.type === "b64"){
                fs.writeFileSync(fp, Buffer.from(r.data, "base64"));
              } else {
                // url: download
                const rr = await fetch(r.data);
                const buf = Buffer.from(await rr.arrayBuffer());
                fs.writeFileSync(fp, buf);
              }
            }
            filename = `/app/gen/${out}`;
          }catch{
            filename = saveSvgFile(kind, seed, accent);
          }
        } else {
          filename = saveSvgFile(kind, seed, accent);
        }
        db.run(
          `INSERT INTO assets(id,user_id,kind,prompt,filename,created_at) VALUES(?,?,?,?,?,?)`,
          [seed, user_id||"", kind, prompt||"", filename, now()],
          ()=> resolve(filename)
        );
      }catch{
        resolve(saveSvgFile(kind, seed, accent));
      }
    });
  });
}

// static
app.use("/app", express.static(PUBLIC_DIR, { maxAge:"5m" }));
app.get("/", (req,res)=> res.redirect("/app/"));

// api
app.get("/api/health", (req,res)=> res.json({ ok:true, service:"cssstudio", ts: now() }));

app.get("/api/me", (req,res)=>{
  const sid = sessionFromReq(req);
  loadSettings((err, settings)=>{
    if (err) return res.status(500).json({ ok:false, error:"SETTINGS_FAIL" });
    if (!sid) return res.json({ ok:true, loggedIn:false, user:null, settings });
    requireUser(req,res,(e,user)=>{
      if (e || !user) return res.json({ ok:true, loggedIn:false, user:null, settings });
      res.json({ ok:true, loggedIn:true, user, settings });
    });
  });
});

app.get("/api/logout", (req,res)=>{
  const sid = sessionFromReq(req);
  if (sid) db.run(`DELETE FROM sessions WHERE sid=?`, [sid], ()=>{});
  clearAllCookies(res);
  res.json({ ok:true });
});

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

app.post("/api/feedback", (req,res)=>{
  const msg = (req.body && req.body.message) ? String(req.body.message).trim() : "";
  if (!msg) return res.status(400).json({ ok:false, error:"MISSING_MESSAGE" });
  const meta = JSON.stringify({ ua:req.headers["user-agent"]||"", ip:req.ip||"", t:now() });
  const id = rid(12);
  requireUser(req,res,(e,user)=>{
    const uid = user ? user.id : "";
    db.run(`INSERT INTO feedback(id,user_id,message,meta,created_at) VALUES(?,?,?,?,?)`, [id,uid,msg,meta,now()], ()=> res.json({ ok:true, id }));
  });
});

app.post("/api/subscribe", (req,res)=>{
  const email = (req.body && req.body.email) ? String(req.body.email).trim() : "";
  const lang = (req.body && req.body.lang) ? String(req.body.lang).trim() : "";
  if (!email || !email.includes("@")) return res.status(400).json({ ok:false, error:"BAD_EMAIL" });
  const id = rid(12);
  requireUser(req,res,(e,user)=>{
    const uid = user ? user.id : "";
    db.run(`INSERT INTO subscribe(id,user_id,email,lang,created_at) VALUES(?,?,?,?,?)`, [id,uid,email,lang||"",now()], ()=> res.json({ ok:true, id }));
  });
});

// Generate/ensure images for Listen/Watch panels.
// kind: bg | disc | video
app.post("/api/assets/ensure", (req,res)=>{
  const kind = String((req.body && req.body.kind) || "").trim();
  const prompt = String((req.body && req.body.prompt) || "").trim();
  const accent = String((req.body && req.body.accent) || "#00ff3a").trim();
  if (!["bg","disc","video"].includes(kind)) return res.status(400).json({ ok:false, error:"BAD_KIND" });
  requireUser(req,res, async (e,user)=>{
    const uid = user ? user.id : "anon";
    const effectivePrompt = prompt || (kind==="bg"
      ? "Futuristic green mystic audio landscape, dark glass UI, neon green energy, sacred geometry, no text"
      : kind==="disc"
        ? "Futuristic glowing green audio disc / film disc, sacred geometry, dark background, no text"
        : "Futuristic video frame background, neon green aura border, dark glass UI, no text");
    const fn = await ensureAsset(uid, kind, effectivePrompt, accent);
    res.json({ ok:true, filename: fn, kind });
  });
});

// OAuth
app.get("/api/auth/google", (req,res)=>{
  try{
    const base = getBaseUrl(req);
    const client_id = mustEnv("CSS_GOOGLE_CLIENT_ID");
    const state = rid(24);
    setStateCookie(res,"css_g_state",state);
    const redirect_uri = `${base}/oauth/google/callback`;
    const u = new URL("https://accounts.google.com/o/oauth2/v2/auth");
    u.searchParams.set("client_id", client_id);
    u.searchParams.set("redirect_uri", redirect_uri);
    u.searchParams.set("response_type","code");
    u.searchParams.set("scope","openid email profile");
    u.searchParams.set("state", state);
    u.searchParams.set("prompt","select_account");
    res.redirect(u.toString());
  }catch(e){ res.status(500).send(String(e.message||e)); }
});

app.get("/oauth/google/callback", async (req,res)=>{
  try{
    const base = getBaseUrl(req);
    const code = String(req.query.code||"");
    const state = String(req.query.state||"");
    const cookieState = readStateCookie(req,"css_g_state");
    if (!code) return res.status(400).send("Missing code");
    if (!state || !cookieState || state !== cookieState) return res.status(400).send("Bad state");
    const client_id = mustEnv("CSS_GOOGLE_CLIENT_ID");
    const client_secret = mustEnv("CSS_GOOGLE_CLIENT_SECRET");
    const redirect_uri = `${base}/oauth/google/callback`;
    const tok = await fetchForm("https://oauth2.googleapis.com/token",{ code, client_id, client_secret, redirect_uri, grant_type:"authorization_code" });
    if (!tok.ok || !tok.json) return res.status(500).send("Token exchange failed");
    const access_token = tok.json.access_token;
    const prof = await fetchJson("https://www.googleapis.com/oauth2/v3/userinfo",{ headers:{ Authorization:`Bearer ${access_token}` } });
    if (!prof.ok || !prof.json) return res.status(500).send("Profile fetch failed");
    const p = prof.json;
    finishLogin(req,res,"google",String(p.sub||""),String(p.email||""),String(p.name||""),String(p.picture||""));
  }catch(e){ res.status(500).send(String(e.message||e)); }
});

app.get("/api/auth/github",(req,res)=>{
  try{
    const base=getBaseUrl(req);
    const client_id=mustEnv("CSS_GITHUB_CLIENT_ID");
    const state=rid(24);
    setStateCookie(res,"css_gh_state",state);
    const redirect_uri=`${base}/oauth/github/callback`;
    const u=new URL("https://github.com/login/oauth/authorize");
    u.searchParams.set("client_id",client_id);
    u.searchParams.set("redirect_uri",redirect_uri);
    u.searchParams.set("scope","read:user user:email");
    u.searchParams.set("state",state);
    res.redirect(u.toString());
  }catch(e){ res.status(500).send(String(e.message||e)); }
});

app.get("/oauth/github/callback", async (req,res)=>{
  try{
    const base=getBaseUrl(req);
    const code=String(req.query.code||"");
    const state=String(req.query.state||"");
    const cookieState=readStateCookie(req,"css_gh_state");
    if(!code) return res.status(400).send("Missing code");
    if(!state || !cookieState || state!==cookieState) return res.status(400).send("Bad state");
    const client_id=mustEnv("CSS_GITHUB_CLIENT_ID");
    const client_secret=mustEnv("CSS_GITHUB_CLIENT_SECRET");
    const redirect_uri=`${base}/oauth/github/callback`;
    const tok=await fetchJson("https://github.com/login/oauth/access_token",{
      method:"POST",
      headers:{ "accept":"application/json","content-type":"application/json" },
      body: JSON.stringify({ client_id, client_secret, code, redirect_uri, state })
    });
    if(!tok.ok || !tok.json) return res.status(500).send("Token exchange failed");
    const access_token=tok.json.access_token;
    const prof=await fetchJson("https://api.github.com/user",{ headers:{ Authorization:`Bearer ${access_token}`,"User-Agent":"cssstudio" } });
    if(!prof.ok || !prof.json) return res.status(500).send("Profile fetch failed");
    let email=String(prof.json.email||"");
    if(!email){
      const em=await fetchJson("https://api.github.com/user/emails",{ headers:{ Authorization:`Bearer ${access_token}`,"User-Agent":"cssstudio" } });
      if(em.ok && Array.isArray(em.json)){
        const primary=em.json.find(x=>x && x.primary) || em.json[0];
        email=primary ? String(primary.email||"") : "";
      }
    }
    finishLogin(req,res,"github",String(prof.json.id||""),email,String(prof.json.name||prof.json.login||""),String(prof.json.avatar_url||""));
  }catch(e){ res.status(500).send(String(e.message||e)); }
});

app.get("/api/auth/facebook",(req,res)=>{
  try{
    const base=getBaseUrl(req);
    const client_id=mustEnv("CSS_FACEBOOK_CLIENT_ID");
    const state=rid(24);
    setStateCookie(res,"css_fb_state",state);
    const redirect_uri=`${base}/oauth/facebook/callback`;
    const u=new URL("https://www.facebook.com/v20.0/dialog/oauth");
    u.searchParams.set("client_id",client_id);
    u.searchParams.set("redirect_uri",redirect_uri);
    u.searchParams.set("state",state);
    u.searchParams.set("scope","public_profile,email");
    res.redirect(u.toString());
  }catch(e){ res.status(500).send(String(e.message||e)); }
});

app.get("/oauth/facebook/callback", async (req,res)=>{
  try{
    const base=getBaseUrl(req);
    const code=String(req.query.code||"");
    const state=String(req.query.state||"");
    const cookieState=readStateCookie(req,"css_fb_state");
    if(!code) return res.status(400).send("Missing code");
    if(!state || !cookieState || state!==cookieState) return res.status(400).send("Bad state");
    const client_id=mustEnv("CSS_FACEBOOK_CLIENT_ID");
    const client_secret=mustEnv("CSS_FACEBOOK_CLIENT_SECRET");
    const redirect_uri=`${base}/oauth/facebook/callback`;
    const tokUrl=new URL("https://graph.facebook.com/v20.0/oauth/access_token");
    tokUrl.searchParams.set("client_id",client_id);
    tokUrl.searchParams.set("client_secret",client_secret);
    tokUrl.searchParams.set("redirect_uri",redirect_uri);
    tokUrl.searchParams.set("code",code);
    const tok=await fetchJson(tokUrl.toString(),{ method:"GET" });
    if(!tok.ok || !tok.json) return res.status(500).send("Token exchange failed");
    const access_token=tok.json.access_token;
    const profUrl=new URL("https://graph.facebook.com/me");
    profUrl.searchParams.set("fields","id,name,email,picture.type(large)");
    profUrl.searchParams.set("access_token",access_token);
    const prof=await fetchJson(profUrl.toString(),{ method:"GET" });
    if(!prof.ok || !prof.json) return res.status(500).send("Profile fetch failed");
    const p=prof.json;
    const avatar=(p.picture && p.picture.data && p.picture.data.url) ? String(p.picture.data.url) : "";
    finishLogin(req,res,"facebook",String(p.id||""),String(p.email||""),String(p.name||""),avatar);
  }catch(e){ res.status(500).send(String(e.message||e)); }
});

app.get("/api/auth/wechat",(req,res)=>{
  try{
    const base=getBaseUrl(req);
    const appid=mustEnv("CSS_WECHAT_CLIENT_ID");
    const mode=String(process.env.CSS_WECHAT_MODE || "qrconnect").trim().toLowerCase();
    const state=rid(24);
    setStateCookie(res,"css_wx_state",state);
    const redirect_uri=encodeURIComponent(`${base}/oauth/wechat/callback`);
    if(mode==="qrconnect"){
      return res.redirect(`https://open.weixin.qq.com/connect/qrconnect?appid=${encodeURIComponent(appid)}&redirect_uri=${redirect_uri}&response_type=code&scope=snsapi_login&state=${encodeURIComponent(state)}#wechat_redirect`);
    }
    res.redirect(`https://open.weixin.qq.com/connect/oauth2/authorize?appid=${encodeURIComponent(appid)}&redirect_uri=${redirect_uri}&response_type=code&scope=snsapi_userinfo&state=${encodeURIComponent(state)}#wechat_redirect`);
  }catch(e){ res.status(500).send(String(e.message||e)); }
});

app.get("/oauth/wechat/callback", async (req,res)=>{
  try{
    const code=String(req.query.code||"");
    const state=String(req.query.state||"");
    const cookieState=readStateCookie(req,"css_wx_state");
    if(!code) return res.status(400).send("Missing code");
    if(!state || !cookieState || state!==cookieState) return res.status(400).send("Bad state");
    const appid=mustEnv("CSS_WECHAT_CLIENT_ID");
    const secret=mustEnv("CSS_WECHAT_CLIENT_SECRET");
    const tokUrl=new URL("https://api.weixin.qq.com/sns/oauth2/access_token");
    tokUrl.searchParams.set("appid",appid);
    tokUrl.searchParams.set("secret",secret);
    tokUrl.searchParams.set("code",code);
    tokUrl.searchParams.set("grant_type","authorization_code");
    const tok=await fetchJson(tokUrl.toString(),{ method:"GET" });
    if(!tok.ok || !tok.json) return res.status(500).send("WeChat token exchange failed");
    if(tok.json.errcode) return res.status(500).send(`WeChat token error: ${tok.json.errcode}`);
    const access_token=tok.json.access_token;
    const openid=tok.json.openid;
    const uiUrl=new URL("https://api.weixin.qq.com/sns/userinfo");
    uiUrl.searchParams.set("access_token",access_token);
    uiUrl.searchParams.set("openid",openid);
    uiUrl.searchParams.set("lang","zh_CN");
    const prof=await fetchJson(uiUrl.toString(),{ method:"GET" });
    if(!prof.ok || !prof.json) return res.status(500).send("WeChat userinfo failed");
    if(prof.json.errcode) return res.status(500).send(`WeChat userinfo error: ${prof.json.errcode}`);
    const p=prof.json;
    finishLogin(req,res,"wechat",String(p.openid||openid||""),"",String(p.nickname||""),String(p.headimgurl||""));
  }catch(e){ res.status(500).send(String(e.message||e)); }
});

app.listen(PORT,"127.0.0.1",()=> console.log(`[cssstudio] listening on http://127.0.0.1:${PORT}`));
EOF
  chown www-data:www-data "${WEB}/server.cjs"
  chmod 644 "${WEB}/server.cjs"
}

write_frontend(){
  log "Writing public files ..."
  mkdir -p "${PUBLIC}" "${GEN_DIR}"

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
      <div class="brand" id="brandText">CSS STUDIO</div>
    </div>

    <div class="right">
      <div id="userChip" class="user-chip hidden"></div>
      <button id="menuBtn" class="pill">Menu</button>
      <div id="menu" class="menu hidden"></div>
    </div>
  </header>

  <main id="stage">
    <div id="logoWrap" class="logo-wrap">
      <div id="disc" class="disc" title="CSS Studio">
        <div class="disc-inner">
          <div class="disc-main" id="logoMain">CSS</div>
          <div class="disc-sub" id="logoSub">STUDIO</div>
        </div>

        <!-- PURE GREEN aura only (no dark-green layer) -->
        <div class="aura aura-main" id="auraMain"></div>
        <div class="aura aura-wave" id="auraWave"></div>

        <!-- progress ring (chips away with playback) -->
        <div class="progress" id="progress"></div>
      </div>

      <div id="tagline" class="tagline">Say “CSS”, witness the miracle.</div>
    </div>

    <!-- CENTER panels: never behind dropdown; dropdown auto-hides on panel open -->
    <section id="panelHost" class="panel-host hidden">
      <div class="panel-head">
        <div id="panelTitle" class="panel-title"></div>
        <button id="panelClose" class="pill small">×</button>
      </div>
      <div id="panelBody" class="panel-body"></div>
    </section>

    <!-- FUTURE modal: mic prompt -->
    <div id="modal" class="modal hidden">
      <div class="modal-card">
        <div class="modal-title" id="modalTitle">Permission Needed</div>
        <div class="modal-text" id="modalText">Enable microphone to use wake word “CSS”.</div>
        <div class="row">
          <button class="btn" id="modalPrimary">Enable Mic</button>
          <button class="pill" id="modalClose">Later</button>
        </div>
        <div class="modal-sub" id="modalSub">Browsers require a user gesture to enable microphone.</div>
      </div>
    </div>

    <!-- Toast -->
    <div id="toast" class="toast hidden"></div>
  </main>

  <script src="./app.js"></script>
</body>
</html>
EOF

  cat > "${PUBLIC}/styles.css" <<'EOF'
:root{
  --accent:#00ff3a;
  --bg:#020503;
  --glass: rgba(18,22,18,.72);
  --glass2: rgba(10,12,10,.62);
  --text: rgba(240,255,240,.92);
  --muted: rgba(240,255,240,.62);

  --disc-desktop-ratio: .20;
  --disc-mobile-ratio: .33;

  --aura: 26px;
  --breath: 2.6s;
  --aura-boost: 0px;
  --aura-wave: 0px;

  --panel-w: min(1040px, 92vw);
  --panel-h: min(700px, 76vh);

  --progress: 0; /* 0..1 */
}

*{ box-sizing:border-box; }
html,body{ height:100%; }
body{
  margin:0;
  background: radial-gradient(ellipse at center, rgba(0,255,58,.12), transparent 60%), var(--bg);
  color:var(--text);
  font-family: ui-sans-serif, system-ui, -apple-system, Segoe UI, Roboto, Helvetica, Arial;
  overflow:hidden;
}

#bg{
  position:fixed; inset:0;
  background:
    radial-gradient(ellipse at center, rgba(0,255,58,.14), transparent 55%),
    radial-gradient(circle at 40% 60%, rgba(0,255,58,.08), transparent 55%),
    radial-gradient(circle at 70% 35%, rgba(0,255,58,.06), transparent 55%);
  pointer-events:none;
  filter: saturate(1.2);
}

.topbar{
  position:fixed; top:0; left:0; right:0;
  display:flex; align-items:center; justify-content:space-between;
  padding: 12px 18px;
  z-index:80;
}
.topbar.hidden{ opacity:0; pointer-events:none; transform: translateY(-8px); transition: .22s; }
.topbar:not(.hidden){ opacity:1; pointer-events:auto; transform:none; transition: .22s; }

.left,.right{ position:relative; }
.brand{ letter-spacing:.36em; font-size:12px; opacity:.65; }

.user-chip{
  display:flex; align-items:center; gap:8px;
  padding: 8px 10px;
  border-radius: 999px;
  border: 1px solid rgba(0,255,58,.18);
  background: rgba(0,0,0,.16);
  margin-right: 10px;
}
.user-chip.hidden{ display:none; }
.user-chip img{ width:22px; height:22px; border-radius:999px; object-fit:cover; }
.user-chip .u{ font-size:12px; opacity:.85; max-width: 220px; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }

.pill{
  background: rgba(30,36,30,.6);
  border: 1px solid rgba(0,255,58,.22);
  color: var(--text);
  border-radius: 999px;
  padding: 10px 12px;
  cursor:pointer;
  user-select:none;
}
.pill.small{ padding: 6px 10px; }

.menu{
  position:absolute;
  top: calc(100% + 10px); /* FIX: never drop to bottom */
  right: 0;
  width: 300px;
  background: var(--glass);
  border: 1px solid rgba(0,255,58,.18);
  border-radius: 14px;
  padding: 10px;
  box-shadow: 0 18px 60px rgba(0,0,0,.5);
  backdrop-filter: blur(14px);
  z-index:90;
}
.left .menu{ left:0; right:auto; }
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
  position:relative;
}

.logo-wrap{
  display:flex;
  flex-direction:column;
  align-items:center;
  justify-content:center;
  gap: 14px;
  transform: translateY(12px);
}

.disc{
  position:relative;
  width: calc(var(--disc-desktop-ratio) * 100vw);
  max-width: 420px;
  aspect-ratio: 1 / 1;
  border-radius: 999px;
  background:
    radial-gradient(circle at 50% 45%, rgba(0,255,58,.42), rgba(0,0,0,.92) 62%);
  box-shadow:
    0 0 0 1px rgba(0,255,58,.20) inset,
    0 0 120px rgba(0,255,58,.26);
  animation: breath var(--breath) ease-in-out infinite;
  cursor:pointer;
}
.disc.logged-in{
  animation: breath var(--breath) ease-in-out infinite, spin 18s linear infinite;
}

.disc-inner{
  position:absolute; inset:0;
  display:flex;
  flex-direction:column;
  align-items:center;
  justify-content:center;
  z-index:3;
}
.disc-main{ font-size: 68px; font-weight: 850; letter-spacing:.04em; }
.disc-sub{ font-size: 14px; letter-spacing:.55em; opacity:.78; margin-top:8px; }

.aura{
  position:absolute;
  inset: -20%;
  border-radius:999px;
  pointer-events:none;
  z-index:2;
}

/* PURE GREEN, visibly pulsing and “radiating” */
.aura-main{
  background: radial-gradient(circle, rgba(0,255,58,.30), rgba(0,255,58,.12) 40%, transparent 68%);
  filter: blur(calc(var(--aura) + var(--aura-boost)));
  opacity: .95;
}
.aura-wave{
  inset: -28%;
  background: radial-gradient(circle, rgba(0,255,58,.22), rgba(0,255,58,.10) 44%, transparent 74%);
  filter: blur(calc(var(--aura) + var(--aura-wave)));
  opacity:.75;
  animation: wave 1.4s ease-in-out infinite;
}

.progress{
  position:absolute;
  inset:-10%;
  border-radius:999px;
  background:
    conic-gradient(from -90deg,
      rgba(0,255,58,.68) calc((1 - var(--progress)) * 1turn),
      rgba(0,255,58,0.06) 0
    );
  -webkit-mask: radial-gradient(circle, transparent 62%, #000 64%);
  mask: radial-gradient(circle, transparent 62%, #000 64%);
  opacity: .95;
  z-index:1;
}

.tagline{ font-size: 12px; opacity:.7; }

.panel-host{
  position:fixed;
  top:50%;
  left:50%;
  transform: translate(-50%,-50%);
  width: var(--panel-w);
  height: var(--panel-h);
  background: var(--glass2);
  border: 1px solid rgba(0,255,58,.18);
  border-radius: 16px;
  box-shadow: 0 18px 80px rgba(0,0,0,.55);
  backdrop-filter: blur(14px);
  padding: 14px 14px 12px;
  z-index:70; /* BELOW dropdown menus (90), BELOW topbar (80), but centered and never covered because menus auto-hide */
}
.panel-host.hidden{ display:none; }

.panel-head{
  display:flex;
  align-items:center;
  justify-content:space-between;
  gap: 10px;
  margin-bottom: 8px;
}
.panel-title{ font-weight:850; letter-spacing:.02em; }
.panel-body{
  height: calc(100% - 46px);
  overflow:auto;
  padding-right: 8px;
}

.kv{ display:grid; grid-template-columns: 180px 1fr; gap: 10px; margin: 10px 0; }
.kv input, .kv select, textarea{
  width:100%;
  background: rgba(0,0,0,.25);
  border: 1px solid rgba(0,255,58,.16);
  border-radius: 10px;
  padding: 10px;
  color: var(--text);
}
textarea{ min-height:140px; resize:vertical; }
.btn{
  background: rgba(0,255,58,.18);
  border: 1px solid rgba(0,255,58,.28);
  color: var(--text);
  border-radius: 10px;
  padding: 10px 12px;
  cursor:pointer;
}
.btn:hover{ background: rgba(0,255,58,.26); }
.row{ display:flex; gap:10px; flex-wrap:wrap; align-items:center; }
.badge{ padding:6px 10px; border-radius:999px; border:1px solid rgba(0,255,58,.22); background: rgba(0,255,58,.08); font-size:12px; }
.card{
  border:1px solid rgba(0,255,58,.12);
  background: rgba(0,0,0,.18);
  border-radius: 14px;
  padding: 12px;
}
.sep{ height:1px; background: rgba(255,255,255,.06); margin:10px 0; }

.modal{
  position:fixed; inset:0;
  display:flex;
  align-items:center;
  justify-content:center;
  background: rgba(0,0,0,.55);
  backdrop-filter: blur(10px);
  z-index:120;
}
.modal.hidden{ display:none; }
.modal-card{
  width: min(520px, 92vw);
  background: rgba(10,12,10,.82);
  border: 1px solid rgba(0,255,58,.22);
  border-radius: 16px;
  padding: 16px;
  box-shadow: 0 18px 90px rgba(0,0,0,.7);
}
.modal-title{ font-weight:900; letter-spacing:.02em; margin-bottom: 8px; }
.modal-text{ opacity:.82; margin-bottom: 12px; line-height:1.4; }
.modal-sub{ opacity:.55; font-size:12px; margin-top: 10px; }

.toast{
  position:fixed;
  bottom: 18px;
  left:50%;
  transform: translateX(-50%);
  background: rgba(10,12,10,.75);
  border: 1px solid rgba(0,255,58,.18);
  border-radius: 999px;
  padding: 10px 14px;
  box-shadow: 0 12px 60px rgba(0,0,0,.55);
  backdrop-filter: blur(10px);
  z-index:110;
  opacity:0;
  transition: .18s;
}
.toast:not(.hidden){ opacity:1; }
.toast.hidden{ display:none; }

@media (max-width: 720px){
  .disc{
    width: calc(var(--disc-mobile-ratio) * 100vw);
    max-width: 320px;
  }
  .disc-main{ font-size: 54px; }
  .topbar{ padding: 10px 12px; }
  .kv{ grid-template-columns: 140px 1fr; }
}

@keyframes breath{
  0%,100%{
    transform: scale(0.985);
    box-shadow: 0 0 0 1px rgba(0,255,58,.20) inset, 0 0 90px rgba(0,255,58,.24);
  }
  50%{
    transform: scale(1.03);
    box-shadow: 0 0 0 1px rgba(0,255,58,.26) inset, 0 0 160px rgba(0,255,58,.34);
  }
}
@keyframes spin{ from{ transform: rotate(0deg);} to{ transform: rotate(360deg);} }
@keyframes wave{
  0%,100%{ transform: scale(1.00); }
  50%{ transform: scale(1.06); }
}
EOF

  cat > "${PUBLIC}/app.js" <<'EOF'
const $ = (s)=>document.querySelector(s);
const el = (tag, cls)=>{ const e=document.createElement(tag); if(cls) e.className=cls; return e; };

let state = { me:null, settings:null, loggedIn:false, lang:"en", langAll:[], audio:null, assets:{ bg:"", disc:"", video:"" } };

const TOP_LANGS = ["en","zh","es","fr","de","ja","ko","pt","ru","ar"];
const ALL_LANGS = [
  ["en","English"],["zh","中文"],["es","Español"],["fr","Français"],["de","Deutsch"],
  ["ja","日本語"],["ko","한국어"],["pt","Português"],["ru","Русский"],["ar","العربية"],
  ["it","Italiano"],["nl","Nederlands"],["sv","Svenska"],["no","Norsk"],["da","Dansk"],
  ["fi","Suomi"],["pl","Polski"],["tr","Türkçe"],["hi","हिन्दी"],["bn","বাংলা"],
  ["vi","Tiếng Việt"],["th","ไทย"],["id","Bahasa Indonesia"],["ms","Bahasa Melayu"],["uk","Українська"],
  ["he","עברית"],["fa","فارسی"],["ur","اردو"],["ta","தமிழ்"],["te","తెలుగు"],
  ["cs","Čeština"],["ro","Română"],["hu","Magyar"],["el","Ελληνικά"],["sr","Srpski"],
  ["sk","Slovenčina"],["hr","Hrvatski"],["bg","Български"],["lt","Lietuvių"],["lv","Latviešu"],
  ["et","Eesti"],["sl","Slovenščina"],["ca","Català"],["gl","Galego"],["eu","Euskara"],
  ["is","Íslenska"],["ga","Gaeilge"],["mt","Malti"],["sq","Shqip"],["mk","Македонски"],
  ["sw","Kiswahili"],["zu","isiZulu"],["af","Afrikaans"],["am","አማርኛ"],["km","ខ្មែរ"],
  ["lo","ລາວ"],["my","မြန်မာ"],["ne","नेपाली"],["si","සිංහල"],["mn","Монгол"],
  ["ka","ქართული"],["hy","Հայերեն"],["az","Azərbaycan"],["kk","Қазақша"],["uz","Oʻzbek"]
];
state.langAll = ALL_LANGS.map(x=>({code:x[0], name:x[1]}));

const I18N = {
  en:{
    menu:"Menu", logout:"Logout",
    studio:"Creation Studio", settings:"Settings", advanced:"Advanced Settings",
    subscribe:"Subscribe", feedback:"Feedback",
    works:"Works", feed:"For You", listen:"Listen", watch:"Watch",
    copy:"Copy", export:"Export", save:"Save",
    email:"Email", msg:"Message",
    mic:"Microphone", wake:"Wake word", capture:"Capture", make:"Create",
    close:"Close", login:"Login",
    more:"More…", less:"Less…",
    enableMicTitle:"Enable Audio Perception",
    enableMicText:"To use the wake word “CSS” and responsive panels, please enable microphone access.",
    enableMicBtn:"Enable Mic",
    later:"Later",
    noMic:"Mic is not enabled yet.",
    generating:"Generating visuals…",
    done:"Done ✅"
  },
  zh:{
    menu:"菜单", logout:"退出",
    studio:"创作台", settings:"设置", advanced:"高级设置",
    subscribe:"订阅", feedback:"反馈",
    works:"作品中心", feed:"为你推荐", listen:"听/音频", watch:"看/视频",
    copy:"复制", export:"导出", save:"保存",
    email:"邮箱", msg:"内容",
    mic:"麦克风", wake:"唤醒咒语", capture:"截取", make:"生成",
    close:"关闭", login:"登录",
    more:"更多…", less:"更少…",
    enableMicTitle:"启用声音感知",
    enableMicText:"要使用唤醒咒语「CSS」与声音响应，请开启麦克风权限。",
    enableMicBtn:"开启麦克风",
    later:"稍后",
    noMic:"麦克风尚未启用。",
    generating:"正在生成视觉…",
    done:"完成 ✅"
  }
};
function t(k){ const lang = state.lang in I18N ? state.lang : "en"; return (I18N[lang]&&I18N[lang][k]) || (I18N.en[k]) || k; }

async function api(path, opts={}){
  const res = await fetch(path, { credentials:"include", ...opts });
  const ct = (res.headers.get("content-type")||"").toLowerCase();
  const txt = await res.text();
  let json = null;
  if (ct.includes("application/json")) { try{ json = JSON.parse(txt); }catch(e){} }
  return { ok: res.ok, status: res.status, txt, json };
}

function toast(msg, ms=1800){
  const node=$("#toast");
  node.textContent=msg;
  node.classList.remove("hidden");
  clearTimeout(toast._t);
  toast._t=setTimeout(()=>node.classList.add("hidden"), ms);
}

function showTopbar(yes){ $("#topbar").classList.toggle("hidden", !yes); }
function showPanel(yes){ $("#panelHost").classList.toggle("hidden", !yes); }
function closeMenus(){ $("#menu").classList.add("hidden"); $("#langMenu").classList.add("hidden"); }
function setMenuLabel(){
  $("#menuBtn").textContent=t("menu");
  $("#langBtn").textContent=(state.lang||"en").toUpperCase();
}

function openPanel(title, nodeOrHtml){
  closeMenus(); // CRITICAL: dropdown never covers panels
  $("#panelTitle").textContent=title;
  const host=$("#panelBody"); host.innerHTML="";
  if (typeof nodeOrHtml==="string"){ const d=el("div",""); d.innerHTML=nodeOrHtml; host.appendChild(d); }
  else host.appendChild(nodeOrHtml);
  showPanel(true);
}
function closePanel(){ showPanel(false); }
$("#panelClose").onclick=closePanel;

function setUserChip(){
  const chip=$("#userChip");
  if (!state.loggedIn || !state.me?.user){
    chip.classList.add("hidden");
    chip.innerHTML="";
    return;
  }
  const u = state.me.user;
  const name = (u.name || u.email || "").trim();
  const avatar = (u.avatar || "").trim();
  chip.classList.remove("hidden");
  chip.innerHTML = `${avatar ? `<img src="${avatar}" alt=""/>` : `<div class="badge">CSS</div>`}<div class="u">${name || "User"}</div>`;
}

function makeMenu(){
  const m=$("#menu"); m.innerHTML="";
  const add=(label, fn)=>{
    const it=el("div","item");
    it.innerHTML=`<div>${label}</div>`;
    it.onclick=()=>{ closeMenus(); fn&&fn(); };
    m.appendChild(it);
  };
  const sep=()=>{ const s=el("div","sep"); m.appendChild(s); };

  // Panels
  if (state.loggedIn){
    add(t("works"), ()=>openWorks());
    add(t("feed"), ()=>openFeed());
    add(t("listen"), ()=>openListen());
    add(t("watch"), ()=>openWatch());
    add(t("studio"), ()=>openStudio());
    sep();
    add(t("settings"), ()=>openSettings(false));
    add(t("advanced"), ()=>openSettings(true));
    add(t("subscribe"), ()=>openSubscribe());
    add(t("feedback"), ()=>openFeedback());
    sep();
    add(t("logout"), async()=>{ await api("/api/logout"); await boot(); });
  } else {
    add("Google", ()=>location.href="/api/auth/google");
    add("GitHub", ()=>location.href="/api/auth/github");
    add("Facebook", ()=>location.href="/api/auth/facebook");
    add("WeChat", ()=>location.href="/api/auth/wechat");
    sep();
    add(t("studio"), ()=>openStudio());
    add(t("settings"), ()=>openSettings(false));
    add(t("advanced"), ()=>openSettings(true));
    add(t("subscribe"), ()=>openSubscribe());
    add(t("feedback"), ()=>openFeedback());
  }
}

function makeLangMenu(){
  const m=$("#langMenu"); m.innerHTML="";

  let expanded = false;

  const addLang=(code,name)=>{
    const it=el("div","item");
    it.innerHTML=`<div>${name}</div>`;
    it.onclick=async()=>{ closeMenus(); state.lang=code; setMenuLabel(); await persistLang(); render(); };
    m.appendChild(it);
  };

  const renderList=()=>{
    m.innerHTML="";
    const list = expanded ? state.langAll : TOP_LANGS.map(c=>state.langAll.find(x=>x.code===c)).filter(Boolean);
    list.forEach(x=>addLang(x.code,x.name));
    const sep=el("div","sep"); m.appendChild(sep);
    const toggle=el("div","item");
    toggle.innerHTML=`<div>${expanded ? t("less") : t("more")}</div>`;
    toggle.onclick=()=>{ expanded=!expanded; renderList(); };
    m.appendChild(toggle);
  };

  renderList();
}

async function persistLang(){
  if (!state.settings) return;
  const next = JSON.parse(JSON.stringify(state.settings));
  next.uiLanguage = state.lang;
  await api("/api/settings",{ method:"POST", headers:{ "content-type":"application/json" }, body: JSON.stringify(next) });
}

function applySettings(){
  const s=state.settings||{};
  const site=s.site||{};
  $("#logoMain").textContent=site.logoMainText||"CSS";
  $("#logoSub").textContent=site.logoSubText||"STUDIO";
  $("#tagline").textContent=site.tagline||"Say “CSS”, witness the miracle.";
  $("#brandText").textContent = (site.brandName||"CSS Studio").toUpperCase();

  document.documentElement.style.setProperty("--accent", site.accentColor||"#00ff3a");
  const v=s.visuals||{};
  if (typeof v.discSizeDesktopRatio==="number") document.documentElement.style.setProperty("--disc-desktop-ratio", String(v.discSizeDesktopRatio));
  if (typeof v.discSizeMobileRatio==="number") document.documentElement.style.setProperty("--disc-mobile-ratio", String(v.discSizeMobileRatio));
  if (typeof v.aura==="number") document.documentElement.style.setProperty("--aura", `${v.aura}px`);
  if (typeof v.breathSeconds==="number") document.documentElement.style.setProperty("--breath", `${v.breathSeconds}s`);
}

function render(){
  setMenuLabel();
  makeMenu();
  makeLangMenu();
  applySettings();
  setUserChip();

  $("#disc").classList.toggle("logged-in", !!state.loggedIn);

  // Logged-in: topbar stays
  if (state.loggedIn) showTopbar(true);
}

/* ---------------- Audio / Voice (high sensitivity for whispers) ---------------- */
function createAudioEngine(){
  const engine = {
    enabled:false,
    wakeEnabled:false,
    wakeWord:"CSS",
    captureOptions:[3,6,10,15],
    captureSeconds:6,
    ctx:null, analyser:null, data:null, stream:null,
    mr:null, chunks:[], chunkTimes:[],
    sr:null,
    audioEl:null,
    playing:false
  };

  engine.setProgress = (p)=> {
    const clamped = Math.max(0, Math.min(1, p||0));
    document.documentElement.style.setProperty("--progress", String(clamped));
  };

  engine._tick = ()=>{
    if (!engine.enabled || !engine.analyser) return;
    engine.analyser.getByteTimeDomainData(engine.data);

    let sum=0;
    for (let i=0;i<engine.data.length;i++){
      const v = (engine.data[i]-128)/128;
      sum += v*v;
    }
    const rms = Math.sqrt(sum/engine.data.length); // ~0..0.5
    const s = state.settings||{};
    const sens = (s.audio?.sensitivity ?? 2.2);
    const auraSens = (s.visuals?.auraSensitivity ?? 2.4);
    const boostMax = (s.visuals?.auraBoostMax ?? 52);

    // Amplify for whispers: nonlinear curve
    const ampRaw = rms * 6.0 * sens;
    const amp = Math.max(0, Math.min(1, Math.pow(ampRaw, 0.65) * auraSens));

    // Big visible aura waves
    const boost = Math.round(amp * boostMax);
    const wave = Math.round(amp * (boostMax * 0.8));
    document.documentElement.style.setProperty("--aura-boost", `${boost}px`);
    document.documentElement.style.setProperty("--aura-wave", `${wave}px`);

    // playback progress
    if (engine.audioEl && engine.playing){
      const d = engine.audioEl.duration || 0;
      const c = engine.audioEl.currentTime || 0;
      engine.setProgress(d ? (c/d) : 0);
      if (d && c >= d - 0.05){
        engine.playing=false;
        engine.setProgress(1);
        setTimeout(()=>engine.setProgress(0), 300);
      }
    }

    requestAnimationFrame(engine._tick);
  };

  engine._startSpeech = ()=>{
    const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
    if (!SR) return;
    try{
      const sr = new SR();
      sr.continuous = true;
      sr.interimResults = true;
      sr.lang = "en-US";
      sr.onresult = (e)=>{
        let text="";
        for (let i=e.resultIndex;i<e.results.length;i++){
          text += (e.results[i][0]?.transcript || "");
        }
        text = String(text).toLowerCase();
        const ww = String(engine.wakeWord||"css").toLowerCase();
        if (text.includes(ww)){
          // Wake => generate a song/opera from capture (best-effort)
          if (state.loggedIn) makeFromCapture(true, engine.captureSeconds);
        }
      };
      sr.onerror = ()=>{};
      sr.onend = ()=>{ if (engine.wakeEnabled) { try{ sr.start(); }catch{} } };
      engine.sr = sr;
      engine.wakeEnabled = true;
      sr.start();
    }catch{}
  };

  engine.enable = async ()=>{
    if (engine.enabled) return true;
    const s = state.settings || {};
    engine.wakeWord = s.site?.wakeWord || "CSS";
    engine.captureOptions = s.audio?.captureSecondsOptions || [3,6,10,15];
    engine.captureSeconds = s.audio?.defaultCaptureSeconds || 6;

    engine.stream = await navigator.mediaDevices.getUserMedia({ audio:true });
    engine.ctx = new (window.AudioContext || window.webkitAudioContext)();
    const src = engine.ctx.createMediaStreamSource(engine.stream);
    engine.analyser = engine.ctx.createAnalyser();
    engine.analyser.fftSize = (s.audio?.fftSize || 2048);
    src.connect(engine.analyser);
    engine.data = new Uint8Array(engine.analyser.fftSize);

    // rolling recorder
    const mr = new MediaRecorder(engine.stream, { mimeType: "audio/webm" });
    engine.mr = mr;
    mr.ondataavailable = (ev)=>{
      if (ev.data && ev.data.size){
        engine.chunks.push(ev.data);
        engine.chunkTimes.push(Date.now());
        const cutoff = Date.now() - 22000;
        while (engine.chunkTimes.length && engine.chunkTimes[0] < cutoff){
          engine.chunkTimes.shift();
          engine.chunks.shift();
        }
      }
    };
    mr.start(1000);

    engine.enabled = true;
    engine._startSpeech();
    requestAnimationFrame(engine._tick);
    toast(`${t("mic")}: ${t("done")}`, 1400);
    return true;
  };

  engine.captureLast = async (seconds)=>{
    seconds = Number(seconds||engine.captureSeconds||6);
    const now = Date.now();
    const cutoff = now - seconds*1000;
    const kept = [];
    for (let i=0;i<engine.chunks.length;i++){
      if (engine.chunkTimes[i] >= cutoff) kept.push(engine.chunks[i]);
    }
    if (!kept.length) return null;
    return new Blob(kept, { type: kept[0].type || "audio/webm" });
  };

  engine.playBlob = (blob, volume=0.9)=>{
    if (!blob) return;
    if (engine.audioEl){ try{ engine.audioEl.pause(); }catch{} }
    const url = URL.createObjectURL(blob);
    const a = new Audio(url);
    a.volume = Math.max(0, Math.min(1, volume));
    engine.audioEl = a;
    engine.playing=true;
    engine.setProgress(0);
    a.onended=()=>{ engine.playing=false; engine.setProgress(1); setTimeout(()=>engine.setProgress(0), 300); };
    a.play().catch(()=>{ engine.playing=false; });
    return a;
  };

  return engine;
}

/* ---------------- Works data & builders ---------------- */
let memory = { works: [] };

const PARTS = ["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"];
function buildJingClassic10(title, style, wiki){
  const lines = [];
  lines.push(`[Title] ${title}`);
  lines.push(`[Style] ${style}`);
  lines.push("");
  for (const p of PARTS){
    lines.push(`[${p}]`);
    lines.push("");
  }
  lines.push("");
  lines.push(`[WIKI]`);
  lines.push(wiki || "");
  return lines.join("\n");
}
function buildOpera3x10(title, style, wiki){
  const blocks = [];
  for (let i=1;i<=3;i++){
    blocks.push(buildJingClassic10(`${title} — Scene Arc ${i}`, style, ""));
    blocks.push("\n");
  }
  blocks.push(`[WIKI]`);
  blocks.push(wiki||"");
  return blocks.join("\n");
}
function nowId(){
  return String(Date.now()) + "_" + Math.random().toString(16).slice(2);
}

/* ---------------- Assets (Listen/Watch must ensure bg/disc/video) ---------------- */
async function ensureVisual(kind){
  if (state.assets[kind]) return state.assets[kind];
  toast(t("generating"), 1200);
  const accent = state.settings?.site?.accentColor || "#00ff3a";
  const r = await api("/api/assets/ensure", {
    method:"POST",
    headers:{ "content-type":"application/json" },
    body: JSON.stringify({ kind, accent })
  });
  if (r.ok && r.json?.ok){
    state.assets[kind] = r.json.filename;
    return state.assets[kind];
  }
  return "";
}

/* ---------------- Panels (centered; dropdown auto hides) ---------------- */
function openWorks(){
  const b=el("div","");
  const row=el("div","row");
  const btnStudio=el("button","btn"); btnStudio.textContent=t("studio");
  btnStudio.onclick=()=>openStudio();
  row.appendChild(btnStudio);

  const btnFeed=el("button","btn"); btnFeed.textContent=t("feed");
  btnFeed.onclick=()=>openFeed();
  row.appendChild(btnFeed);

  b.appendChild(row);
  b.appendChild(el("div","sep"));

  if (!memory.works.length){
    const c=el("div","card");
    c.innerHTML=`<div class="badge">${t("works")}</div><p style="opacity:.8;margin:10px 0 0">Create from wake word “CSS” (after enabling mic), or use Creation Studio.</p>`;
    b.appendChild(c);
    openPanel(t("works"), b);
    return;
  }

  memory.works.slice().reverse().forEach(item=>{
    const c=el("div","card");
    const head=el("div","row");
    head.style.justifyContent="space-between";

    const left=el("div","");
    left.style.display="flex";
    left.style.gap="10px";
    left.style.alignItems="center";

    const titleBtn=el("button","btn");
    titleBtn.textContent=item.title;
    titleBtn.style.flex="1";
    titleBtn.style.textAlign="left";

    const meta=el("div","badge");
    meta.textContent = new Date(item.createdAt).toLocaleString();

    left.appendChild(titleBtn);
    left.appendChild(meta);

    const right=el("div","row");
    const bListen=el("button","btn"); bListen.textContent=t("listen");
    const bWatch=el("button","btn"); bWatch.textContent=t("watch");
    right.appendChild(bListen);
    right.appendChild(bWatch);

    head.appendChild(left);
    head.appendChild(right);

    const body=el("div","");
    body.style.marginTop="10px";
    body.style.display="none";

    const styleLine=el("div","badge"); styleLine.textContent = item.style || "";
    const pre=el("textarea","");
    pre.value=item.text||"";
    pre.style.minHeight="260px";

    const tools=el("div","row");
    const copy=el("button","btn"); copy.textContent=t("copy");
    copy.onclick=async()=>{ await navigator.clipboard.writeText(item.text||""); toast(t("done")); };
    const exp=el("button","btn"); exp.textContent=t("export");
    exp.onclick=()=>{
      const blob=new Blob([item.text||""],{type:"text/plain"});
      const a=document.createElement("a"); a.href=URL.createObjectURL(blob);
      a.download=(item.title||"work").replace(/[^\w.-]+/g,"_")+".txt"; a.click();
      setTimeout(()=>URL.revokeObjectURL(a.href),500);
    };
    tools.appendChild(copy);
    tools.appendChild(exp);

    body.appendChild(styleLine);
    body.appendChild(el("div","sep"));
    body.appendChild(pre);
    body.appendChild(el("div","sep"));
    body.appendChild(tools);

    titleBtn.onclick=()=>{ body.style.display = (body.style.display==="none") ? "block" : "none"; };
    bListen.onclick=()=>openListen(item);
    bWatch.onclick=()=>openWatch(item);

    c.appendChild(head);
    c.appendChild(body);
    b.appendChild(c);
    b.appendChild(el("div","sep"));
  });

  openPanel(t("works"), b);
}

function openFeed(){
  const b=el("div","");
  const c=el("div","card");
  c.innerHTML=`<h3 style="margin:0 0 8px">${t("feed")}</h3>
    <p style="opacity:.78;margin:0">Live timeline of your works (not a placeholder). New creations appear here instantly.</p>`;
  b.appendChild(c);
  b.appendChild(el("div","sep"));

  memory.works.slice().reverse().slice(0,12).forEach(item=>{
    const cc=el("div","card");
    cc.innerHTML=`<div class="row"><span class="badge">${item.kind}</span><span class="badge">${new Date(item.createdAt).toLocaleString()}</span></div>
      <div style="margin-top:8px;font-weight:800">${item.title}</div>
      <div style="opacity:.75;margin-top:6px">${(item.style||"")}</div>
      <div class="row" style="margin-top:10px">
        <button class="btn">${t("listen")}</button>
        <button class="btn">${t("watch")}</button>
        <button class="btn">${t("works")}</button>
      </div>`;
    const bs=cc.querySelectorAll("button");
    bs[0].onclick=()=>openListen(item);
    bs[1].onclick=()=>openWatch(item);
    bs[2].onclick=()=>openWorks();
    b.appendChild(cc);
    b.appendChild(el("div","sep"));
  });

  openPanel(t("feed"), b);
}

function captureButtons(onPick){
  const row=el("div","row");
  const opts = state.settings?.audio?.captureSecondsOptions || [3,6,10,15];
  opts.forEach(s=>{
    const b=el("button","btn");
    b.textContent=`${s}s`;
    b.onclick=()=>onPick(s);
    row.appendChild(b);
  });
  return row;
}

async function openListen(work){
  await ensureVisual("bg");
  await ensureVisual("disc");

  const b=el("div","");
  const title = work?.title || t("listen");
  const bg = state.assets.bg;
  const disc = state.assets.disc;

  const hero=el("div","card");
  hero.style.background = `linear-gradient(rgba(0,0,0,.40), rgba(0,0,0,.65)), url("${bg}") center/cover no-repeat`;
  hero.innerHTML=`<div class="row" style="justify-content:space-between;align-items:flex-start">
      <div>
        <div class="badge">${t("listen")}</div>
        <h3 style="margin:8px 0 6px">${title}</h3>
        <div style="opacity:.78">${work?.style || ""}</div>
      </div>
      <img src="${disc}" alt="" style="width:120px;height:120px;border-radius:999px;border:1px solid rgba(0,255,58,.22);box-shadow:0 0 30px rgba(0,255,58,.24)"/>
    </div>
    <div class="sep"></div>
    <div class="row">
      <label class="badge">Volume</label>
      <input id="vol" type="range" min="0" max="1" step="0.01" value="0.90" style="width:220px"/>
      <button class="btn" id="play">${t("make")}</button>
      <button class="pill" id="stop">${t("close")}</button>
    </div>
    <div style="opacity:.72;margin-top:10px">${t("capture")}:</div>`;

  const caps=captureButtons(async (sec)=>{
    await makeFromCapture(true, sec, "audio");
    // auto play: uses captured blob
    const last = memory.works[memory.works.length-1];
    if (last?.blob && state.audio) state.audio.playBlob(last.blob, Number($("#vol").value||0.9));
  });

  hero.appendChild(caps);
  b.appendChild(hero);

  // local upload (kept)
  const up=el("div","card");
  up.innerHTML=`<div class="badge">Local audio (optional)</div>
    <div class="row" style="margin-top:10px">
      <input id="file" type="file" accept="audio/*"/>
    </div>`;
  b.appendChild(el("div","sep"));
  b.appendChild(up);

  openPanel(t("listen"), b);

  const vol = hero.querySelector("#vol");
  hero.querySelector("#play").onclick=async()=>{
    await makeFromCapture(false, 0, "audio");
    toast(t("done"));
  };
  hero.querySelector("#stop").onclick=()=>{ closePanel(); };

  up.querySelector("#file").onchange=(e)=>{
    const f=e.target.files && e.target.files[0];
    if (!f) return;
    const blob=f;
    const a = state.audio?.playBlob(blob, Number(vol.value||0.9));
    if (a) a.volume = Number(vol.value||0.9);
  };
  vol.oninput=()=>{
    if (state.audio?.audioEl) state.audio.audioEl.volume = Number(vol.value||0.9);
  };
}

async function openWatch(work){
  await ensureVisual("video");

  const b=el("div","");
  const title = work?.title || t("watch");
  const poster = state.assets.video;

  const isPortrait = Math.random() < 0.5;
  const ratio = isPortrait ? "9 / 16" : "16 / 9";

  const frame=el("div","card");
  frame.innerHTML=`
    <div class="row" style="justify-content:space-between;align-items:flex-start">
      <div>
        <div class="badge">${t("watch")}</div>
        <h3 style="margin:8px 0 6px">${title}</h3>
        <div style="opacity:.78">${work?.style || ""}</div>
      </div>
      <div class="badge">Aspect ${isPortrait ? "9:16" : "16:9"}</div>
    </div>
    <div class="sep"></div>
    <div id="vbox" style="position:relative; width:100%; aspect-ratio:${ratio}; border-radius:14px;
      background: linear-gradient(rgba(0,0,0,.35), rgba(0,0,0,.65)), url('${poster}') center/cover no-repeat;
      border:1px solid rgba(0,255,58,.18);
      box-shadow: 0 0 50px rgba(0,255,58,.18);
      overflow:hidden;">
      <div style="position:absolute; inset:0; border-radius:14px; pointer-events:none;
        background: conic-gradient(from -90deg, rgba(0,255,58,.70) calc((1 - var(--progress)) * 1turn), rgba(0,255,58,0.06) 0);
        -webkit-mask: radial-gradient(circle, transparent 68%, #000 69%);
        mask: radial-gradient(circle, transparent 68%, #000 69%);
        opacity:.95;"></div>
      <video id="vid" playsinline autoplay muted loop style="width:100%;height:100%;object-fit:cover;opacity:.86"></video>
    </div>
    <div class="sep"></div>
    <div class="row">
      <label class="badge">Volume</label>
      <input id="vvol" type="range" min="0" max="1" step="0.01" value="0.80" style="width:220px"/>
      <button class="btn" id="pick">${t("make")}</button>
    </div>
    <div style="opacity:.72;margin-top:10px">${t("capture")}:</div>
  `;

  const caps=captureButtons(async (sec)=>{
    await makeFromCapture(true, sec, "video");
    toast(t("done"));
  });
  frame.appendChild(caps);

  const up=el("div","card");
  up.innerHTML=`<div class="badge">Local video (optional)</div>
    <div class="row" style="margin-top:10px">
      <input id="vfile" type="file" accept="video/*"/>
    </div>`;

  b.appendChild(frame);
  b.appendChild(el("div","sep"));
  b.appendChild(up);

  openPanel(t("watch"), b);

  const vid=frame.querySelector("#vid");
  const vvol=frame.querySelector("#vvol");
  vvol.oninput=()=>{ vid.volume = Number(vvol.value||0.8); };
  vid.volume = Number(vvol.value||0.8);
  // default: silent loop without source until user picks a file
  up.querySelector("#vfile").onchange=(e)=>{
    const f=e.target.files && e.target.files[0];
    if (!f) return;
    vid.src = URL.createObjectURL(f);
    vid.muted = false;
    vid.play().catch(()=>{});
  };

  frame.querySelector("#pick").onclick=async()=>{
    await makeFromCapture(false, 0, "video");
    toast(t("done"));
  };
}

/* ---------------- Creation Studio (replaces lyric workshop; 11 boxes; templates; refresh style) ---------------- */
function openStudio(){
  const b=el("div","");

  const card=el("div","card");
  card.innerHTML=`
    <div class="row" style="justify-content:space-between">
      <div class="badge">${t("studio")}</div>
      <div class="row">
        <button class="btn" id="gen10">生成京典</button>
        <button class="btn" id="genOp">生成歌剧(3×10)</button>
        <button class="btn" id="copyAll">${t("copy")}</button>
        <button class="btn" id="exp">${t("export")}</button>
      </div>
    </div>
    <div class="sep"></div>
    <div class="kv"><div>Title</div><div><input id="title" placeholder="Title"/></div></div>
    <div class="kv"><div>Music Style</div>
      <div class="row" style="width:100%">
        <input id="style" placeholder="Style / instrumentation / vocal"/>
        <button class="btn" id="styleRnd" title="Refresh style">↻</button>
      </div>
    </div>
    <div class="kv"><div>Template</div>
      <div class="row" style="width:100%">
        <select id="tpl" style="flex:1">
          <option value="jing10">京典十节圣诗</option>
        </select>
        <button class="pill" id="tplAdd">+</button>
        <button class="pill" id="tplDel">−</button>
      </div>
    </div>
  `;

  const fields=el("div","");
  const mkBox=(label)=>{
    const c=el("div","card");
    c.innerHTML=`<div class="row" style="justify-content:space-between"><div style="font-weight:900">[${label}]</div></div>
      <textarea data-label="${label}" placeholder="Paste or write here…"></textarea>`;
    return c;
  };

  const renderBoxes=(countSets)=>{
    fields.innerHTML="";
    for (let s=1; s<=countSets; s++){
      if (countSets>1){
        const h=el("div","badge"); h.textContent=`Opera Block ${s}`;
        fields.appendChild(h);
        fields.appendChild(el("div","sep"));
      }
      PARTS.forEach(p=>{
        fields.appendChild(mkBox(p));
        fields.appendChild(el("div","sep"));
      });
    }
    fields.appendChild(mkBox("WIKI"));
  };

  const styleRand=()=>{
    const pool=[
      "Cinematic Neon Ritual / Choir + Synth + Deep Drums / Whisper-to-Anthem",
      "Green Mystic Ambient / Glass Pads + Sub Bass + Minimal Percussion",
      "Epic Symphonic Rock / Choir + Strings + Electric Guitar Soar",
      "Future Opera / Hybrid Orchestra + Modular Synth + Sacred Percussion"
    ];
    return pool[Math.floor(Math.random()*pool.length)];
  };

  const assembleExport=()=>{
    const title = card.querySelector("#title").value.trim() || "Untitled";
    const style = card.querySelector("#style").value.trim() || styleRand();
    const boxes = Array.from(fields.querySelectorAll("textarea"));
    const get=(label)=>{
      const ta = boxes.find(x=>x.dataset.label===label);
      return ta ? ta.value : "";
    };
    const wiki = get("WIKI");
    let out = [];
    out.push(`[Title] ${title}`);
    out.push(`[Style] ${style}`);
    out.push("");
    // include each section, with [Section: optional subtitle] first line if user wrote it
    const taList = boxes.filter(x=>x.dataset.label!=="WIKI");
    taList.forEach(ta=>{
      out.push(`[${ta.dataset.label}]`);
      out.push(String(ta.value||"").trim());
      out.push("");
    });
    out.push(`[WIKI]`);
    out.push(String(wiki||"").trim());
    return out.join("\n");
  };

  renderBoxes(1);

  card.querySelector("#styleRnd").onclick=()=>{ card.querySelector("#style").value = styleRand(); };

  card.querySelector("#gen10").onclick=()=>{
    if (!card.querySelector("#style").value.trim()) card.querySelector("#style").value = styleRand();
    renderBoxes(1);
    toast(t("done"));
  };
  card.querySelector("#genOp").onclick=()=>{
    if (!card.querySelector("#style").value.trim()) card.querySelector("#style").value = styleRand();
    renderBoxes(3);
    toast(t("done"));
  };

  card.querySelector("#copyAll").onclick=async()=>{
    await navigator.clipboard.writeText(assembleExport());
    toast(t("done"));
  };
  card.querySelector("#exp").onclick=()=>{
    const blob=new Blob([assembleExport()],{type:"text/plain"});
    const a=document.createElement("a"); a.href=URL.createObjectURL(blob);
    a.download="cssstudio_creation_studio.txt"; a.click();
    setTimeout(()=>URL.revokeObjectURL(a.href),500);
  };

  // template library minimal: stored in localStorage
  const tplSel=card.querySelector("#tpl");
  const loadTpls=()=>{
    const tpls = JSON.parse(localStorage.getItem("cssstudio_tpls")||"[]");
    // keep default
    const keep = new Set(["jing10"]);
    tpls.forEach(x=>keep.add(x.id));
    // rebuild
    tplSel.innerHTML = `<option value="jing10">京典十节圣诗</option>`;
    tpls.forEach(x=>{
      const o=document.createElement("option");
      o.value=x.id; o.textContent=x.name;
      tplSel.appendChild(o);
    });
  };
  loadTpls();
  card.querySelector("#tplAdd").onclick=()=>{
    const name = prompt("Template name?");
    if (!name) return;
    const id = "tpl_" + Math.random().toString(16).slice(2);
    const tpls = JSON.parse(localStorage.getItem("cssstudio_tpls")||"[]");
    tpls.push({ id, name });
    localStorage.setItem("cssstudio_tpls", JSON.stringify(tpls));
    loadTpls();
    toast(t("done"));
  };
  card.querySelector("#tplDel").onclick=()=>{
    const id = tplSel.value;
    if (id==="jing10") return;
    const tpls = JSON.parse(localStorage.getItem("cssstudio_tpls")||"[]").filter(x=>x.id!==id);
    localStorage.setItem("cssstudio_tpls", JSON.stringify(tpls));
    loadTpls();
    toast(t("done"));
  };

  b.appendChild(card);
  b.appendChild(el("div","sep"));
  b.appendChild(fields);

  openPanel(t("studio"), b);
}

/* ---------------- Settings (expanded core power; normal vs advanced) ---------------- */
function openSettings(adv){
  const s=state.settings||{};
  const next=JSON.parse(JSON.stringify(s||{}));
  next.site = next.site || {};
  next.visuals = next.visuals || {};
  next.audio = next.audio || {};
  next.advanced = next.advanced || {};
  next.advanced.enableProviders = next.advanced.enableProviders || {google:true,github:true,facebook:true,wechat:true};

  const b=el("div","");
  const add=(k, val, cb)=>{
    const r=el("div","kv");
    r.innerHTML=`<div>${k}</div><div><input value="${String(val??"")}" /></div>`;
    r.querySelector("input").oninput=(e)=>cb(e.target.value);
    b.appendChild(r);
  };
  const addNum=(k,val,cb,step="0.01")=>{
    const r=el("div","kv");
    r.innerHTML=`<div>${k}</div><div><input type="number" step="${step}" value="${String(val??"")}" /></div>`;
    r.querySelector("input").oninput=(e)=>cb(Number(e.target.value));
    b.appendChild(r);
  };
  const addBool=(k,val,cb)=>{
    const r=el("div","kv");
    r.innerHTML=`<div>${k}</div><div><select><option value="1">ON</option><option value="0">OFF</option></select></div>`;
    const sel=r.querySelector("select");
    sel.value = val ? "1" : "0";
    sel.onchange=()=>cb(sel.value==="1");
    b.appendChild(r);
  };

  add("Brand Name", next.site.brandName||"CSS Studio", v=>next.site.brandName=v);
  add("Logo Main", next.site.logoMainText||"CSS", v=>next.site.logoMainText=v);
  add("Logo Sub", next.site.logoSubText||"STUDIO", v=>next.site.logoSubText=v);
  add("Tagline", next.site.tagline||"", v=>next.site.tagline=v);
  add("Wake Word", next.site.wakeWord||"CSS", v=>next.site.wakeWord=v);
  add("Accent Color", next.site.accentColor||"#00ff3a", v=>next.site.accentColor=v);

  addNum("Desktop Ratio (1/5)", next.visuals.discSizeDesktopRatio??0.20, v=>next.visuals.discSizeDesktopRatio=v);
  addNum("Mobile Ratio (1/3)", next.visuals.discSizeMobileRatio??0.33, v=>next.visuals.discSizeMobileRatio=v);

  if (adv){
    addNum("Aura Base(px)", next.visuals.aura??26, v=>next.visuals.aura=v, "1");
    addNum("Aura Sensitivity", next.visuals.auraSensitivity??2.4, v=>next.visuals.auraSensitivity=v, "0.1");
    addNum("Aura Boost Max(px)", next.visuals.auraBoostMax??52, v=>next.visuals.auraBoostMax=v, "1");
    addNum("Breath Seconds", next.visuals.breathSeconds??2.6, v=>next.visuals.breathSeconds=v, "0.1");
    addNum("Menu auto hide (logged out, seconds)", next.visuals.menuAutoHideSecondsLoggedOut??5, v=>next.visuals.menuAutoHideSecondsLoggedOut=v, "1");

    addNum("Mic sensitivity", next.audio.sensitivity??2.2, v=>next.audio.sensitivity=v, "0.1");
    addNum("FFT size", next.audio.fftSize??2048, v=>next.audio.fftSize=v, "128");
    addBool("Prompt mic on home", next.audio.autoPromptMicOnHome??true, v=>next.audio.autoPromptMicOnHome=v);
    addBool("Prompt mic after login", next.audio.autoPromptMicAfterLogin??true, v=>next.audio.autoPromptMicAfterLogin=v);

    addBool("Keep top menu logged-in", next.advanced.keepTopMenuLoggedIn??true, v=>next.advanced.keepTopMenuLoggedIn=v);
    addBool("Providers: Google", next.advanced.enableProviders.google??true, v=>next.advanced.enableProviders.google=v);
    addBool("Providers: GitHub", next.advanced.enableProviders.github??true, v=>next.advanced.enableProviders.github=v);
    addBool("Providers: Facebook", next.advanced.enableProviders.facebook??true, v=>next.advanced.enableProviders.facebook=v);
    addBool("Providers: WeChat", next.advanced.enableProviders.wechat??true, v=>next.advanced.enableProviders.wechat=v);
  }

  const row=el("div","row");
  const save=el("button","btn"); save.textContent=t("save");
  save.onclick=async()=>{
    const r=await api("/api/settings",{ method:"POST", headers:{ "content-type":"application/json" }, body: JSON.stringify(next) });
    if(r.ok && r.json?.ok){ state.settings=r.json.settings; render(); toast(t("done")); }
    else toast("Save failed", 1500);
  };
  row.appendChild(save);
  b.appendChild(row);

  openPanel(adv ? t("advanced") : t("settings"), b);
}

function openSubscribe(){
  const b=el("div","");
  b.innerHTML=`
    <div class="card">
      <div class="kv"><div>${t("email")}</div><div><input id="em" placeholder="you@example.com"/></div></div>
      <div class="kv"><div>Language</div><div><input id="lg" value="${(state.lang||"en")}"/></div></div>
      <div class="row"><button class="btn" id="go">${t("subscribe")}</button></div>
    </div>
  `;
  b.querySelector("#go").onclick=async()=>{
    const email=b.querySelector("#em").value.trim();
    const lang=b.querySelector("#lg").value.trim();
    const r=await api("/api/subscribe",{ method:"POST", headers:{ "content-type":"application/json" }, body: JSON.stringify({ email, lang }) });
    if(r.ok && r.json?.ok) toast(t("done")); else toast("Subscribe failed", 1500);
  };
  openPanel(t("subscribe"), b);
}

function openFeedback(){
  const b=el("div","");
  b.innerHTML=`
    <div class="card">
      <div class="kv"><div>${t("msg")}</div><div><textarea id="m" placeholder="Tell us anything..."></textarea></div></div>
      <div class="row"><button class="btn" id="go">${t("feedback")}</button></div>
    </div>
  `;
  b.querySelector("#go").onclick=async()=>{
    const message=b.querySelector("#m").value.trim();
    const r=await api("/api/feedback",{ method:"POST", headers:{ "content-type":"application/json" }, body: JSON.stringify({ message }) });
    if(r.ok && r.json?.ok) toast(t("done")); else toast("Send failed", 1500);
  };
  openPanel(t("feedback"), b);
}

/* ---------------- Make-from-capture (3/6/10/15 => title + work + auto play) ---------------- */
async function makeFromCapture(useCapture, seconds=6, mode="audio"){
  // must have mic for capture generation; if not, still create a text-only work
  let blob=null;
  if (useCapture){
    if (!state.audio?.enabled){
      toast(t("noMic"), 1500);
    } else {
      blob = await state.audio.captureLast(seconds);
    }
  }

  const titleSeed = blob ? `CSS ${seconds}s` : `CSS Invocation`;
  const title = `${titleSeed} — ${new Date().toLocaleTimeString()}`;
  const style = "Cinematic Neon Ritual / Green Aura / Choir + Synth + Deep Drums";

  const wiki = "Wiki / source / references (optional)";
  const text = (mode==="video")
    ? buildOpera3x10(title, style, wiki)
    : buildJingClassic10(title, style, wiki);

  const item = {
    id: nowId(),
    title,
    style,
    createdAt: Date.now(),
    kind: blob ? `${seconds}s capture` : "no capture",
    text,
    blob
  };
  memory.works.push(item);

  // auto play if we have blob
  if (blob && state.audio){
    const vol = $("#panelBody")?.querySelector("#vol");
    const v = vol ? Number(vol.value||0.9) : 0.9;
    state.audio.playBlob(blob, v);
  }

  // jump to Works view (per your spec)
  openWorks();
}

/* ---------------- Menus & interactions ---------------- */
$("#menuBtn").onclick=(e)=>{ e.stopPropagation(); $("#menu").classList.toggle("hidden"); $("#langMenu").classList.add("hidden"); };
$("#langBtn").onclick=(e)=>{ e.stopPropagation(); $("#langMenu").classList.toggle("hidden"); $("#menu").classList.add("hidden"); };
document.addEventListener("click", ()=> closeMenus());

/* ---------------- Mic prompt modal (on home; and after login) ---------------- */
function showModal(title, text, primaryLabel, onPrimary){
  $("#modalTitle").textContent=title;
  $("#modalText").textContent=text;
  $("#modalPrimary").textContent=primaryLabel;
  $("#modal").classList.remove("hidden");
  $("#modalPrimary").onclick=async()=>{ try{ await onPrimary(); } finally{ $("#modal").classList.add("hidden"); } };
  $("#modalClose").onclick=()=>$("#modal").classList.add("hidden");
}

async function boot(){
  closeMenus(); showPanel(false);

  const me = await api("/api/me");
  if (me.ok && me.json){
    state.me = me.json;
    state.loggedIn = !!me.json.loggedIn;
    state.settings = me.json.settings || null;
    state.lang = (me.json.settings && me.json.settings.uiLanguage) ? me.json.settings.uiLanguage : "en";
  } else {
    state.loggedIn=false; state.settings=null; state.lang="en";
  }

  if (!state.audio) state.audio = createAudioEngine();
  render();

  // logged-out: click anywhere shows topbar for N seconds
  document.body.onclick=()=>{
    if (!state.loggedIn){
      showTopbar(true);
      clearTimeout(boot._t);
      const secs = (state.settings?.visuals?.menuAutoHideSecondsLoggedOut) || 5;
      boot._t = setTimeout(()=>{ showTopbar(false); closeMenus(); }, secs*1000);
    }
  };

  // Mic prompt:
  const wantHome = !!(state.settings?.audio?.autoPromptMicOnHome ?? true);
  const wantAfterLogin = !!(state.settings?.audio?.autoPromptMicAfterLogin ?? true);

  const shouldPrompt = (!state.audio.enabled) && (wantHome || (state.loggedIn && wantAfterLogin));
  if (shouldPrompt){
    // FUTURISTIC friendly prompt (requires user gesture)
    showModal(
      t("enableMicTitle"),
      t("enableMicText"),
      t("enableMicBtn"),
      async ()=>{
        await state.audio.enable();
        toast(`${t("mic")}: ${t("done")}`, 1400);
      }
    );
  }
}
boot();

/* Disc click:
   - if mic not enabled -> open modal
   - if logged in and mic enabled -> treat as quick “no-capture create” (per your earlier spec)
*/
$("#disc").onclick=async (e)=>{
  e.stopPropagation();
  if (!state.audio?.enabled){
    showModal(t("enableMicTitle"), t("enableMicText"), t("enableMicBtn"), async()=>state.audio.enable());
    return;
  }
  if (state.loggedIn){
    await makeFromCapture(false, 0, "audio");
  } else {
    toast(`${t("mic")}: ${t("done")}`, 1400);
  }
};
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

ExecStartPre=/bin/sh -lc 'pids="\$(/usr/sbin/ss -lptn "sport = :3000" 2>/dev/null | sed -n "s/.*pid=\\([0-9]\\+\\).*/\\1/p" | sort -u)"; if [ -n "\$pids" ]; then echo "[cssstudio] killing pids on :3000 => \$pids"; kill -TERM \$pids 2>/dev/null || true; sleep 1; kill -KILL \$pids 2>/dev/null || true; fi'
ExecStartPre=/bin/sh -lc 'echo "[cssstudio] env sanity:"; \
  test -f ${ENV_FILE} || (echo "[cssstudio] MISSING ${ENV_FILE}" && exit 1); \
  . ${ENV_FILE}; \
  echo "  PORT=\${PORT:-3000}"; \
  echo "  CSS_WECHAT_MODE=\${CSS_WECHAT_MODE:-qrconnect}"; \
  echo "  CSS_WECHAT_CLIENT_ID=\${CSS_WECHAT_CLIENT_ID:+set}"; \
  echo "  CSS_WECHAT_CLIENT_SECRET=\${CSS_WECHAT_CLIENT_SECRET:+set}"; \
  echo "  CSS_SESSION_SECRET=\${CSS_SESSION_SECRET:+set}"; \
  echo "  OPENAI_API_KEY=\${OPENAI_API_KEY:+set}"; \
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
sudo systemctl status cssstudio --no-pager -l | sed -n '1,90p'
EOF
  cat > /usr/local/bin/cssstudio-stop <<'EOF'
#!/usr/bin/env bash
sudo systemctl stop cssstudio || true
EOF
  cat > /usr/local/bin/cssstudio-restart <<'EOF'
#!/usr/bin/env bash
sudo systemctl restart cssstudio
sudo systemctl status cssstudio --no-pager -l | sed -n '1,90p'
EOF
  cat > /usr/local/bin/cssstudio-status <<'EOF'
#!/usr/bin/env bash
sudo systemctl status cssstudio --no-pager -l
EOF
  cat > /usr/local/bin/cssstudio-logs <<'EOF'
#!/usr/bin/env bash
sudo journalctl -u cssstudio -n 250 --no-pager
EOF
  chmod +x /usr/local/bin/cssstudio-*
}

write_ssl_or_selfsigned(){
  local le_dir="/etc/letsencrypt/live/${DOMAIN}"
  local ssl_dir="/etc/ssl/cssstudio"
  mkdir -p "${ssl_dir}"

  if [ -f "${le_dir}/fullchain.pem" ] && [ -f "${le_dir}/privkey.pem" ]; then
    log "Using existing Let's Encrypt cert for ${DOMAIN}"
    echo "ssl_certificate ${le_dir}/fullchain.pem;" > "${ssl_dir}/ssl.conf"
    echo "ssl_certificate_key ${le_dir}/privkey.pem;" >> "${ssl_dir}/ssl.conf"
    return
  fi

  log "No Let's Encrypt cert found; generating self-signed to enable 443 ..."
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
  # RULE: end with cssstudio-start
  if command -v cssstudio-start >/dev/null 2>&1; then
    log "Starting via cssstudio-start ..."
    cssstudio-start || true
  else
    log "Starting systemd service ${APP_NAME} ..."
    systemctl start "${APP_NAME}" || true
    systemctl status "${APP_NAME}" --no-pager -l | sed -n '1,120p' || true
  fi

  log "Quick checks:"
  curl -sS http://127.0.0.1:3000/api/health | cat || true
  echo
  curl -sS http://127.0.0.1/api/health | cat || true
  echo
  curl -sS https://${DOMAIN}/api/health | cat || true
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