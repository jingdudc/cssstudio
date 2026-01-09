#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# CSS Studio v2 — One-click Deploy + Migrate (Idempotent)
# - Start with stop, end with start
# - CJS backend (server.cjs) + public frontend
# - SQLite (works/users/subscriptions/panels/announcements + soft delete + versioning)
# - OAuth: Google/GitHub/Facebook + WeChat callback (token+user+db+session)
# - Stripe: Test/Live auto-detect by key prefix (sk_test_/sk_live_)
# - Optional migration: rsync/scp from old server if CSS_MIGRATE_FROM is set
#
# Usage (on server):
#   sudo bash cssstudio_script.sh
#
# Optional migration env (recommended to export before run):
#   export CSS_MIGRATE_FROM="jing@OLD_IP:/var/www/cssstudio"
#   export CSS_MIGRATE_SSH_KEY="/root/.ssh/id_ed25519"   # optional
#
# Required env file (script will create if missing):
#   /etc/cssstudio/cssstudio.env
# ============================================================

APP_ROOT="/var/www/cssstudio"
WEB="${APP_ROOT}/web"
PUBLIC="${APP_ROOT}/public"
DATA="${APP_ROOT}/data"
ENV_DIR="/etc/cssstudio"
ENV_FILE="${ENV_DIR}/cssstudio.env"
NGINX_AVAIL="/etc/nginx/sites-available/cssstudio"
NGINX_EN="/etc/nginx/sites-enabled/cssstudio"
SVC="/etc/systemd/system/cssstudio.service"

log(){ echo "[cssstudio_script] $*"; }

need_cmd(){ command -v "$1" >/dev/null 2>&1; }

# ---------------------------
# 0) stop first (as requested)
# ---------------------------
log "Stopping via cssstudio-stop (if exists) ..."
if need_cmd cssstudio-stop; then cssstudio-stop || true; fi
log "Stopping systemd service cssstudio (if exists) ..."
systemctl stop cssstudio >/dev/null 2>&1 || true

# Also hard-kill anything on 127.0.0.1:3000 to avoid EADDRINUSE loops
log "Ensuring port 3000 is free ..."
pids="$(/usr/sbin/ss -lptn "sport = :3000" 2>/dev/null | sed -n 's/.*pid=\([0-9]\+\).*/\1/p' | sort -u || true)"
if [ -n "${pids:-}" ]; then
  log "Killing pids on :3000 => ${pids}"
  kill -TERM ${pids} 2>/dev/null || true
  sleep 1
  kill -KILL ${pids} 2>/dev/null || true
fi

# ---------------------------
# 1) directories + ownership
# ---------------------------
log "Preparing directories ..."
mkdir -p "${APP_ROOT}" "${WEB}" "${PUBLIC}" "${DATA}" "${ENV_DIR}"
touch "${DATA}/.keep"
chown -R www-data:www-data "${APP_ROOT}" || true

# ---------------------------
# 2) optional migration
# ---------------------------
# If CSS_MIGRATE_FROM is set, pull:
#  - data/cssstudio.db
#  - data/uploads (if exists)
#  - data/assets (if exists)
#  - /etc/cssstudio/cssstudio.env (if exists on remote path)
# Idempotent: only pulls if local db missing or CSS_MIGRATE_FORCE=1
MIGRATE_FROM="${CSS_MIGRATE_FROM:-}"
MIGRATE_FORCE="${CSS_MIGRATE_FORCE:-0}"
MIGRATE_SSH_KEY="${CSS_MIGRATE_SSH_KEY:-}"

if [ -n "${MIGRATE_FROM}" ]; then
  if [ "${MIGRATE_FORCE}" = "1" ] || [ ! -f "${DATA}/cssstudio.db" ]; then
    log "Migration requested from: ${MIGRATE_FROM}"
    tmpdir="$(mktemp -d)"
    cleanup(){ rm -rf "${tmpdir}" >/dev/null 2>&1 || true; }
    trap cleanup EXIT

    # prefer rsync if available
    if need_cmd rsync; then
      log "Migrating via rsync ..."
      RSYNC_SSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
      if [ -n "${MIGRATE_SSH_KEY}" ]; then RSYNC_SSH="${RSYNC_SSH} -i ${MIGRATE_SSH_KEY}"; fi
      rsync -avz -e "${RSYNC_SSH}" --ignore-missing-args \
        "${MIGRATE_FROM}/data/cssstudio.db" "${tmpdir}/" || true
      rsync -avz -e "${RSYNC_SSH}" --ignore-missing-args \
        "${MIGRATE_FROM}/data/uploads/" "${tmpdir}/uploads/" || true
      rsync -avz -e "${RSYNC_SSH}" --ignore-missing-args \
        "${MIGRATE_FROM}/data/assets/" "${tmpdir}/assets/" || true
      rsync -avz -e "${RSYNC_SSH}" --ignore-missing-args \
        "${MIGRATE_FROM}/../etc/cssstudio/cssstudio.env" "${tmpdir}/cssstudio.env" || true
    else
      log "rsync not found; trying scp ..."
      SCP="scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
      if [ -n "${MIGRATE_SSH_KEY}" ]; then SCP="${SCP} -i ${MIGRATE_SSH_KEY}"; fi
      ${SCP} "${MIGRATE_FROM}/data/cssstudio.db" "${tmpdir}/cssstudio.db" || true
      # best effort for dirs (fallback)
      need_cmd tar && {
        SSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
        if [ -n "${MIGRATE_SSH_KEY}" ]; then SSH="${SSH} -i ${MIGRATE_SSH_KEY}"; fi
        # pull uploads/assets if they exist
        ${SSH} "${MIGRATE_FROM%:*}" "test -d '${MIGRATE_FROM#*:}/data/uploads' && tar -C '${MIGRATE_FROM#*:}/data' -czf - uploads || true" > "${tmpdir}/uploads.tgz" || true
        ${SSH} "${MIGRATE_FROM%:*}" "test -d '${MIGRATE_FROM#*:}/data/assets' && tar -C '${MIGRATE_FROM#*:}/data' -czf - assets || true" > "${tmpdir}/assets.tgz" || true
        ${SSH} "${MIGRATE_FROM%:*}" "test -f '/etc/cssstudio/cssstudio.env' && cat /etc/cssstudio/cssstudio.env || true" > "${tmpdir}/cssstudio.env" || true
      }
    fi

    if [ -f "${tmpdir}/cssstudio.db" ]; then
      log "Restoring migrated DB ..."
      install -m 0644 -o www-data -g www-data "${tmpdir}/cssstudio.db" "${DATA}/cssstudio.db"
    fi
    if [ -d "${tmpdir}/uploads" ]; then
      log "Restoring migrated uploads ..."
      rm -rf "${DATA}/uploads" || true
      mkdir -p "${DATA}/uploads"
      cp -a "${tmpdir}/uploads/." "${DATA}/uploads/" || true
      chown -R www-data:www-data "${DATA}/uploads" || true
    elif [ -f "${tmpdir}/uploads.tgz" ] && [ -s "${tmpdir}/uploads.tgz" ]; then
      log "Restoring migrated uploads (tgz) ..."
      rm -rf "${DATA}/uploads" || true
      mkdir -p "${DATA}"
      tar -C "${DATA}" -xzf "${tmpdir}/uploads.tgz" || true
      chown -R www-data:www-data "${DATA}/uploads" || true
    fi
    if [ -d "${tmpdir}/assets" ]; then
      log "Restoring migrated assets ..."
      rm -rf "${DATA}/assets" || true
      mkdir -p "${DATA}/assets"
      cp -a "${tmpdir}/assets/." "${DATA}/assets/" || true
      chown -R www-data:www-data "${DATA}/assets" || true
    elif [ -f "${tmpdir}/assets.tgz" ] && [ -s "${tmpdir}/assets.tgz" ]; then
      log "Restoring migrated assets (tgz) ..."
      rm -rf "${DATA}/assets" || true
      mkdir -p "${DATA}"
      tar -C "${DATA}" -xzf "${tmpdir}/assets.tgz" || true
      chown -R www-data:www-data "${DATA}/assets" || true
    fi
    if [ -f "${tmpdir}/cssstudio.env" ] && [ -s "${tmpdir}/cssstudio.env" ]; then
      if [ ! -f "${ENV_FILE}" ]; then
        log "Restoring migrated env file to ${ENV_FILE} (since it didn't exist) ..."
        install -m 0600 -o root -g root "${tmpdir}/cssstudio.env" "${ENV_FILE}"
      else
        log "Env file already exists; not overwriting ${ENV_FILE}"
      fi
    fi
  else
    log "Migration skipped (local DB exists and CSS_MIGRATE_FORCE!=1)."
  fi
fi

# ---------------------------
# 3) env file (idempotent)
# ---------------------------
if [ ! -f "${ENV_FILE}" ]; then
  log "Creating default env at ${ENV_FILE} ..."
  cat > "${ENV_FILE}" <<'EOF'
# CSS Studio runtime env
PORT=3000
CSS_BASE_URL=https://cssstudio.app
CSS_SESSION_SECRET=change-me-now

# Admin
CSS_ADMIN_EMAILS=jingdudc@gmail.com

# OAuth (set these)
CSS_GOOGLE_CLIENT_ID=
CSS_GOOGLE_CLIENT_SECRET=
CSS_GITHUB_CLIENT_ID=
CSS_GITHUB_CLIENT_SECRET=
CSS_FACEBOOK_CLIENT_ID=
CSS_FACEBOOK_CLIENT_SECRET=
CSS_WECHAT_CLIENT_ID=
CSS_WECHAT_CLIENT_SECRET=
CSS_WECHAT_MODE=qrconnect

# Stripe (optional)
STRIPE_SECRET_KEY=
STRIPE_WEBHOOK_SECRET=
STRIPE_PRICE_CREATOR=

# OpenAI (optional, for future generation)
OPENAI_API_KEY=
EOF
  chmod 600 "${ENV_FILE}"
fi

# ---------------------------
# 4) node/npm sanity (no apt auto-install to avoid held packages)
# ---------------------------
if ! need_cmd node; then
  log "ERROR: node not found. Please install Node.js v20+ and re-run."
  exit 1
fi
if ! need_cmd npm; then
  log "ERROR: npm not found. Please install npm and re-run."
  exit 1
fi

# ---------------------------
# 5) web/package.json (force ensure deps)
# ---------------------------
log "Writing ${WEB}/package.json ..."
cat > "${WEB}/package.json" <<'EOF'
{
  "name": "cssstudio",
  "private": true,
  "type": "commonjs",
  "scripts": { "start": "node server.cjs" },
  "dependencies": {
    "express": "^4.19.2",
    "cookie-parser": "^1.4.6",
    "sqlite3": "^5.1.7",
    "stripe": "^16.12.0"
  }
}
EOF

# install deps (idempotent)
log "Installing npm deps (idempotent) ..."
cd "${WEB}"
npm install --omit=dev --no-audit --no-fund >/dev/null

# ---------------------------
# 6) server.cjs (full backend)
# ---------------------------
log "Writing ${WEB}/server.cjs ..."
cat > "${WEB}/server.cjs" <<'EOF'
/* CSS Studio server.cjs — CJS, Node 20+ (uses global fetch) */
const express = require("express");
const cookieParser = require("cookie-parser");
const crypto = require("crypto");
const path = require("path");
const fs = require("fs");
const sqlite3 = require("sqlite3").verbose();

const PORT = process.env.PORT ? Number(process.env.PORT) : 3000;
const BASE_URL = String(process.env.CSS_BASE_URL || "").trim() || "https://cssstudio.app";
const SESSION_SECRET = String(process.env.CSS_SESSION_SECRET || "change-me");
const ADMIN_EMAILS = String(process.env.CSS_ADMIN_EMAILS || "jingdudc@gmail.com")
  .split(",").map(s => s.trim().toLowerCase()).filter(Boolean);

const STRIPE_SECRET_KEY = String(process.env.STRIPE_SECRET_KEY || "").trim();
const STRIPE_WEBHOOK_SECRET = String(process.env.STRIPE_WEBHOOK_SECRET || "").trim();
const STRIPE_PRICE_CREATOR = String(process.env.STRIPE_PRICE_CREATOR || "").trim();

const app = express();
app.disable("x-powered-by");

const ROOT = path.resolve(__dirname, "..");
const PUBLIC_DIR = path.join(ROOT, "public");
const DATA_DIR = path.join(ROOT, "data");
fs.mkdirSync(DATA_DIR, { recursive: true });
const DB_PATH = path.join(DATA_DIR, "cssstudio.db");

const db = new sqlite3.Database(DB_PATH);
function run(sql, params = []) {
  return new Promise((res, rej) => db.run(sql, params, function (err) { err ? rej(err) : res(this); }));
}
function get(sql, params = []) {
  return new Promise((res, rej) => db.get(sql, params, (err, row) => err ? rej(err) : res(row)));
}
function all(sql, params = []) {
  return new Promise((res, rej) => db.all(sql, params, (err, rows) => err ? rej(err) : res(rows)));
}

function nowMs(){ return Date.now(); }
function uuid(){ return crypto.randomUUID(); }
function hmac(s){ return crypto.createHmac("sha256", SESSION_SECRET).update(s).digest("hex"); }
function b64u(buf){ return Buffer.from(buf).toString("base64url"); }
function json(x){ return JSON.stringify(x); }
function safeUrl(u){
  try { const x = new URL(u); return x.toString(); } catch { return ""; }
}

async function migrate(){
  await run(`PRAGMA journal_mode=WAL;`);
  await run(`PRAGMA foreign_keys=ON;`);

  await run(`CREATE TABLE IF NOT EXISTS users(
    id TEXT PRIMARY KEY,
    provider TEXT NOT NULL,
    provider_user_id TEXT NOT NULL,
    email TEXT,
    name TEXT,
    avatar_url TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    UNIQUE(provider, provider_user_id)
  );`);

  await run(`CREATE TABLE IF NOT EXISTS sessions(
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    FOREIGN KEY(user_id) REFERENCES users(id)
  );`);
  await run(`CREATE INDEX IF NOT EXISTS idx_sessions_user ON sessions(user_id);`);
  await run(`CREATE INDEX IF NOT EXISTS idx_sessions_expires ON sessions(expires_at);`);

  await run(`CREATE TABLE IF NOT EXISTS works(
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    kind TEXT NOT NULL,               -- song|opera|video
    title TEXT NOT NULL,
    style TEXT NOT NULL,
    payload_json TEXT NOT NULL,       -- standard payload
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    deleted_at INTEGER NOT NULL DEFAULT 0,
    version INTEGER NOT NULL DEFAULT 1,
    FOREIGN KEY(user_id) REFERENCES users(id)
  );`);
  await run(`CREATE INDEX IF NOT EXISTS idx_works_user ON works(user_id);`);
  await run(`CREATE INDEX IF NOT EXISTS idx_works_deleted ON works(deleted_at);`);

  await run(`CREATE TABLE IF NOT EXISTS work_versions(
    id TEXT PRIMARY KEY,
    work_id TEXT NOT NULL,
    user_id TEXT NOT NULL,
    version INTEGER NOT NULL,
    snapshot_json TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    FOREIGN KEY(work_id) REFERENCES works(id),
    FOREIGN KEY(user_id) REFERENCES users(id)
  );`);
  await run(`CREATE INDEX IF NOT EXISTS idx_work_versions_work ON work_versions(work_id);`);

  await run(`CREATE TABLE IF NOT EXISTS panels(
    id TEXT PRIMARY KEY,
    owner_user_id TEXT NOT NULL,
    key TEXT NOT NULL,
    type TEXT NOT NULL, -- page|modal|widget
    title_i18n_json TEXT NOT NULL,
    schema_json TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    order_index INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    deleted_at INTEGER NOT NULL DEFAULT 0,
    FOREIGN KEY(owner_user_id) REFERENCES users(id)
  );`);
  await run(`CREATE INDEX IF NOT EXISTS idx_panels_owner ON panels(owner_user_id);`);

  await run(`CREATE TABLE IF NOT EXISTS announcements(
    id TEXT PRIMARY KEY,
    owner_user_id TEXT NOT NULL,
    content_i18n_json TEXT NOT NULL,
    starts_at INTEGER NOT NULL,
    ends_at INTEGER NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    FOREIGN KEY(owner_user_id) REFERENCES users(id)
  );`);
  await run(`CREATE INDEX IF NOT EXISTS idx_anno_time ON announcements(starts_at, ends_at);`);

  await run(`CREATE TABLE IF NOT EXISTS subscriptions(
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    status TEXT NOT NULL,           -- none|trialing|active|past_due|canceled
    stripe_customer_id TEXT,
    stripe_subscription_id TEXT,
    trial_ends_at INTEGER NOT NULL DEFAULT 0,
    current_period_end INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    FOREIGN KEY(user_id) REFERENCES users(id)
  );`);
  await run(`CREATE UNIQUE INDEX IF NOT EXISTS idx_sub_user ON subscriptions(user_id);`);

  await run(`CREATE TABLE IF NOT EXISTS usage_daily(
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    day_yyyymmdd TEXT NOT NULL,
    gen_count INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    UNIQUE(user_id, day_yyyymmdd),
    FOREIGN KEY(user_id) REFERENCES users(id)
  );`);

  // default policy: free 10/day, creator plan full
  await run(`CREATE TABLE IF NOT EXISTS plan_policy(
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    policy_json TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    UNIQUE(name)
  );`);
  const defaultPolicy = {
    free: { daily_generate_limit: 10, panels: ["home","feed","listen","watch","creator","works","subscribe","feedback","settings"], features: { oauth:true, saveWorks:true } },
    creator: { daily_generate_limit: 9999, panels: ["*"], features: { all:true }, trial_days: 90, price_monthly_usd: 0.99 }
  };
  const exists = await get(`SELECT id FROM plan_policy WHERE name=?`, ["default"]);
  if (!exists) {
    await run(`INSERT INTO plan_policy(id,name,policy_json,created_at,updated_at) VALUES(?,?,?,?,?)`,
      [uuid(), "default", json(defaultPolicy), nowMs(), nowMs()]);
  }
}

function setCookie(res, name, value, opts = {}){
  const base = {
    httpOnly: true,
    sameSite: "Lax",
    secure: true,
    path: "/",
    ...opts
  };
  res.cookie(name, value, base);
}

async function createSession(res, userId){
  const sid = uuid();
  const now = nowMs();
  const ttlMs = 1000 * 60 * 60 * 24 * 30; // 30 days
  await run(`INSERT INTO sessions(id,user_id,created_at,expires_at) VALUES(?,?,?,?)`, [sid, userId, now, now + ttlMs]);
  const token = `${sid}.${hmac(sid)}`;
  setCookie(res, "css_session", token, { maxAge: ttlMs });
}

async function getUserFromReq(req){
  const token = req.cookies.css_session || "";
  const [sid, sig] = token.split(".");
  if (!sid || !sig) return null;
  if (hmac(sid) !== sig) return null;
  const s = await get(`SELECT * FROM sessions WHERE id=?`, [sid]).catch(()=>null);
  if (!s) return null;
  if (Number(s.expires_at) < nowMs()) return null;
  const u = await get(`SELECT * FROM users WHERE id=?`, [s.user_id]).catch(()=>null);
  return u || null;
}

function requireAuth(req,res,next){
  getUserFromReq(req).then(u=>{
    if(!u) return res.status(401).json({ok:false,error:"unauthorized"});
    req.user=u; next();
  }).catch(e=>res.status(500).json({ok:false,error:String(e)}));
}
function requireAdmin(req,res,next){
  requireAuth(req,res,()=>{
    const email = String(req.user.email||"").toLowerCase();
    if (!ADMIN_EMAILS.includes(email)) return res.status(403).json({ok:false,error:"forbidden"});
    next();
  });
}

function providerConfig(){
  return {
    google: {
      clientId: String(process.env.CSS_GOOGLE_CLIENT_ID||"").trim(),
      clientSecret: String(process.env.CSS_GOOGLE_CLIENT_SECRET||"").trim(),
      authUrl: "https://accounts.google.com/o/oauth2/v2/auth",
      tokenUrl: "https://oauth2.googleapis.com/token",
      userUrl: "https://openidconnect.googleapis.com/v1/userinfo",
      scope: "openid email profile",
      cbPath: "/oauth/google/callback"
    },
    github: {
      clientId: String(process.env.CSS_GITHUB_CLIENT_ID||"").trim(),
      clientSecret: String(process.env.CSS_GITHUB_CLIENT_SECRET||"").trim(),
      authUrl: "https://github.com/login/oauth/authorize",
      tokenUrl: "https://github.com/login/oauth/access_token",
      userUrl: "https://api.github.com/user",
      scope: "read:user user:email",
      cbPath: "/oauth/github/callback"
    },
    facebook: {
      clientId: String(process.env.CSS_FACEBOOK_CLIENT_ID||"").trim(),
      clientSecret: String(process.env.CSS_FACEBOOK_CLIENT_SECRET||"").trim(),
      authUrl: "https://www.facebook.com/v19.0/dialog/oauth",
      tokenUrl: "https://graph.facebook.com/v19.0/oauth/access_token",
      userUrl: "https://graph.facebook.com/me?fields=id,name,email,picture",
      scope: "email public_profile",
      cbPath: "/oauth/facebook/callback"
    },
    wechat: {
      appid: String(process.env.CSS_WECHAT_CLIENT_ID||"").trim(),
      secret: String(process.env.CSS_WECHAT_CLIENT_SECRET||"").trim(),
      mode: String(process.env.CSS_WECHAT_MODE||"qrconnect").trim().toLowerCase() || "qrconnect",
      cbPath: "/oauth/wechat/callback"
    }
  };
}

function buildState(){
  return crypto.randomBytes(24).toString("hex");
}

async function fetchJson(url, opts){
  const r = await fetch(url, opts);
  const ct = (r.headers.get("content-type")||"").toLowerCase();
  const text = await r.text();
  if (!r.ok) throw new Error(`HTTP ${r.status} ${r.statusText} :: ${text.slice(0,300)}`);
  if (ct.includes("application/json")) return JSON.parse(text);
  // github token endpoint can return urlencoded when Accept not json
  if (text.includes("=") && text.includes("&")) {
    const sp = new URLSearchParams(text);
    const obj = {};
    for (const [k,v] of sp.entries()) obj[k]=v;
    return obj;
  }
  return JSON.parse(text);
}

function appUrl(p){ return safeUrl(BASE_URL.replace(/\/+$/,"") + p); }

function defaultSettings(){
  return {
    uiLanguage: "en",
    site: { brandName:"CSS Studio", tagline:"Say “CSS”, witness the miracle.", wakeWord:"CSS", logoMainText:"CSS", logoSubText:"STUDIO", accentColor:"#00ff3a" },
    visuals: {
      discSize: 360, aura: 22, breathSeconds: 2.8,
      swirl: 0.18, drift: 0.12,
      bgPreset: "green_mystic",
      glassMode: true,
      auraBoost: 2.8,         // make it sensitive
      logoDesktopWidthFrac: 0.20, // 1/5
      logoMobileWidthFrac: 0.33   // 1/3
    },
    i18n: { enabled:true, popular:["en","zh","es","fr","de","ja","ko","pt","it","hi"], showAll:false },
    subscription: {
      freeDailyLimit: 10,
      creatorTrialDays: 90,
      creatorPriceMonthlyUSD: 0.99
    },
    panels: { showUnauthedMenuOnTapSeconds: 5 }
  };
}

// Body parsing
app.use((req,res,next)=>{
  res.setHeader("Cache-Control","no-store");
  next();
});
app.use(cookieParser());
app.use(express.json({ limit:"2mb" })); // for normal JSON

// Stripe webhook requires raw
app.post("/api/stripe/webhook",
  express.raw({ type: "*/*", limit:"2mb" }),
  async (req,res)=>{
    try{
      if(!STRIPE_SECRET_KEY || !STRIPE_WEBHOOK_SECRET) return res.status(400).send("stripe not configured");
      const Stripe = require("stripe");
      const stripe = Stripe(STRIPE_SECRET_KEY);
      const sig = req.headers["stripe-signature"];
      const event = stripe.webhooks.constructEvent(req.body, sig, STRIPE_WEBHOOK_SECRET);

      if(event.type === "checkout.session.completed"){
        const s = event.data.object;
        const userId = String(s.client_reference_id || "");
        const subId = String(s.subscription || "");
        const custId = String(s.customer || "");
        const now = nowMs();
        if(userId){
          const row = await get(`SELECT id FROM subscriptions WHERE user_id=?`, [userId]).catch(()=>null);
          if(row){
            await run(`UPDATE subscriptions SET status=?, stripe_customer_id=?, stripe_subscription_id=?, updated_at=? WHERE user_id=?`,
              ["active", custId||null, subId||null, now, userId]);
          }else{
            await run(`INSERT INTO subscriptions(id,user_id,status,stripe_customer_id,stripe_subscription_id,trial_ends_at,current_period_end,created_at,updated_at)
              VALUES(?,?,?,?,?,?,?,?,?)`,
              [uuid(), userId, "active", custId||null, subId||null, 0, 0, now, now]);
          }
        }
      }
      return res.json({received:true});
    }catch(e){
      return res.status(400).send(String(e));
    }
  }
);

// Serve static
app.use("/public", express.static(PUBLIC_DIR, { maxAge: "1h", etag: true }));

// Home clean domain => /
app.get("/", (req,res)=> res.redirect(302, "/app"));
app.get("/app", (req,res)=> res.sendFile(path.join(PUBLIC_DIR, "index.html")));
app.get("/app/:panel", (req,res)=> res.sendFile(path.join(PUBLIC_DIR, "index.html")));

// Health
app.get("/api/health", (req,res)=> res.json({ ok:true, ts: nowMs() }));

// Me + settings
app.get("/api/me", async (req,res)=>{
  const u = await getUserFromReq(req);
  const settings = defaultSettings();
  if(!u) return res.json({ ok:true, loggedIn:false, user:null, settings });
  return res.json({
    ok:true, loggedIn:true,
    user: { id:u.id, email:u.email, name:u.name, avatar_url:u.avatar_url, provider:u.provider },
    settings,
    isAdmin: ADMIN_EMAILS.includes(String(u.email||"").toLowerCase())
  });
});

app.get("/api/logout", async (req,res)=>{
  setCookie(res, "css_session", "", { maxAge: 0 });
  setCookie(res, "css_g_state", "", { maxAge: 0 });
  setCookie(res, "css_gh_state", "", { maxAge: 0 });
  setCookie(res, "css_fb_state", "", { maxAge: 0 });
  setCookie(res, "css_wx_state", "", { maxAge: 0 });
  res.json({ ok:true });
});

// ---------- OAuth start ----------
app.get("/api/auth/:provider", async (req,res)=>{
  const p = String(req.params.provider||"").trim().toLowerCase();
  const cfg = providerConfig();
  if(!cfg[p]) return res.status(404).send("unknown provider");

  const state = buildState();
  const maxAge = 10*60*1000;

  if(p==="google"){
    setCookie(res,"css_g_state",state,{maxAge});
    const c = cfg.google;
    const redirectUri = appUrl(c.cbPath);
    const u = new URL(c.authUrl);
    u.searchParams.set("client_id", c.clientId||"");
    u.searchParams.set("redirect_uri", redirectUri);
    u.searchParams.set("response_type","code");
    u.searchParams.set("scope", c.scope);
    u.searchParams.set("state", state);
    u.searchParams.set("prompt","select_account");
    return res.redirect(302,u.toString());
  }
  if(p==="github"){
    setCookie(res,"css_gh_state",state,{maxAge});
    const c = cfg.github;
    const redirectUri = appUrl(c.cbPath);
    const u = new URL(c.authUrl);
    u.searchParams.set("client_id", c.clientId||"");
    u.searchParams.set("redirect_uri", redirectUri);
    u.searchParams.set("scope", c.scope);
    u.searchParams.set("state", state);
    return res.redirect(302,u.toString());
  }
  if(p==="facebook"){
    setCookie(res,"css_fb_state",state,{maxAge});
    const c = cfg.facebook;
    const redirectUri = appUrl(c.cbPath);
    const u = new URL(c.authUrl);
    u.searchParams.set("client_id", c.clientId||"");
    u.searchParams.set("redirect_uri", redirectUri);
    u.searchParams.set("response_type","code");
    u.searchParams.set("scope", c.scope);
    u.searchParams.set("state", state);
    return res.redirect(302,u.toString());
  }
  if(p==="wechat"){
    setCookie(res,"css_wx_state",state,{maxAge});
    const c = cfg.wechat;
    const redirectUri = appUrl(c.cbPath);
    const base = c.mode==="oauth2" ? "https://open.weixin.qq.com/connect/oauth2/authorize" : "https://open.weixin.qq.com/connect/qrconnect";
    const u = new URL(base);
    u.searchParams.set("appid", c.appid||"");
    u.searchParams.set("redirect_uri", redirectUri);
    u.searchParams.set("response_type","code");
    u.searchParams.set("scope", c.mode==="oauth2" ? "snsapi_userinfo" : "snsapi_login");
    u.searchParams.set("state", state);
    u.hash = "#wechat_redirect";
    return res.redirect(302,u.toString());
  }
  return res.status(500).send("not implemented");
});

// ---------- OAuth callbacks ----------
async function upsertUser({provider, providerUserId, email, name, avatarUrl}){
  const now = nowMs();
  let u = await get(`SELECT * FROM users WHERE provider=? AND provider_user_id=?`, [provider, providerUserId]).catch(()=>null);
  if(u){
    await run(`UPDATE users SET email=?, name=?, avatar_url=?, updated_at=? WHERE id=?`,
      [email||null, name||null, avatarUrl||null, now, u.id]);
    u = await get(`SELECT * FROM users WHERE id=?`, [u.id]);
    return u;
  }
  const id = uuid();
  await run(`INSERT INTO users(id,provider,provider_user_id,email,name,avatar_url,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?)`,
    [id, provider, providerUserId, email||null, name||null, avatarUrl||null, now, now]);
  return await get(`SELECT * FROM users WHERE id=?`, [id]);
}

app.get("/oauth/google/callback", async (req,res)=>{
  try{
    const state = String(req.query.state||"");
    if(!state || state !== String(req.cookies.css_g_state||"")) return res.status(400).send("bad state");
    const code = String(req.query.code||"");
    const c = providerConfig().google;
    if(!c.clientId || !c.clientSecret) return res.status(500).send("Google not configured");
    const redirectUri = appUrl(c.cbPath);

    const token = await fetchJson(c.tokenUrl, {
      method:"POST",
      headers:{ "content-type":"application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        code, client_id:c.clientId, client_secret:c.clientSecret, redirect_uri:redirectUri, grant_type:"authorization_code"
      }).toString()
    });
    const accessToken = token.access_token;
    const user = await fetchJson(c.userUrl, {
      headers:{ "authorization": `Bearer ${accessToken}` }
    });
    const u = await upsertUser({
      provider:"google",
      providerUserId: String(user.sub||user.id||""),
      email: String(user.email||""),
      name: String(user.name||user.email||""),
      avatarUrl: String(user.picture||"")
    });
    await createSession(res, u.id);
    return res.redirect(302, "/app");
  }catch(e){
    return res.status(500).send(String(e));
  }
});

app.get("/oauth/github/callback", async (req,res)=>{
  try{
    const state = String(req.query.state||"");
    if(!state || state !== String(req.cookies.css_gh_state||"")) return res.status(400).send("bad state");
    const code = String(req.query.code||"");
    const c = providerConfig().github;
    if(!c.clientId || !c.clientSecret) return res.status(500).send("GitHub not configured");
    const redirectUri = appUrl(c.cbPath);

    const tok = await fetchJson(c.tokenUrl, {
      method:"POST",
      headers:{
        "content-type":"application/x-www-form-urlencoded",
        "accept":"application/json"
      },
      body: new URLSearchParams({
        client_id:c.clientId, client_secret:c.clientSecret, code, redirect_uri:redirectUri, state
      }).toString()
    });
    const accessToken = tok.access_token || tok.token || "";
    if(!accessToken) throw new Error("No access_token from GitHub");
    const user = await fetchJson(c.userUrl, {
      headers:{
        "authorization": `Bearer ${accessToken}`,
        "user-agent":"cssstudio"
      }
    });

    // email may be null; try extra endpoint
    let email = user.email || "";
    if(!email){
      try{
        const emails = await fetchJson("https://api.github.com/user/emails",{
          headers:{ "authorization":`Bearer ${accessToken}`, "user-agent":"cssstudio" }
        });
        const primary = Array.isArray(emails) ? emails.find(x=>x.primary) : null;
        email = primary?.email || (emails?.[0]?.email || "");
      }catch{}
    }

    const u = await upsertUser({
      provider:"github",
      providerUserId: String(user.id||""),
      email: String(email||""),
      name: String(user.name||user.login||email||""),
      avatarUrl: String(user.avatar_url||"")
    });
    await createSession(res, u.id);
    return res.redirect(302, "/app");
  }catch(e){
    return res.status(500).send(String(e));
  }
});

app.get("/oauth/facebook/callback", async (req,res)=>{
  try{
    const state = String(req.query.state||"");
    if(!state || state !== String(req.cookies.css_fb_state||"")) return res.status(400).send("bad state");
    const code = String(req.query.code||"");
    const c = providerConfig().facebook;
    if(!c.clientId || !c.clientSecret) return res.status(500).send("Facebook not configured");
    const redirectUri = appUrl(c.cbPath);

    const tokenUrl = new URL(c.tokenUrl);
    tokenUrl.searchParams.set("client_id", c.clientId);
    tokenUrl.searchParams.set("client_secret", c.clientSecret);
    tokenUrl.searchParams.set("redirect_uri", redirectUri);
    tokenUrl.searchParams.set("code", code);

    const tok = await fetchJson(tokenUrl.toString(), { method:"GET" });
    const accessToken = tok.access_token || "";
    if(!accessToken) throw new Error("No access_token from Facebook");

    const user = await fetchJson(`${c.userUrl}&access_token=${encodeURIComponent(accessToken)}`, { method:"GET" });
    const avatar = user.picture?.data?.url || "";
    const u = await upsertUser({
      provider:"facebook",
      providerUserId: String(user.id||""),
      email: String(user.email||""),
      name: String(user.name||user.email||""),
      avatarUrl: String(avatar||"")
    });
    await createSession(res, u.id);
    return res.redirect(302, "/app");
  }catch(e){
    return res.status(500).send(String(e));
  }
});

// WeChat callback: code -> access_token -> userinfo -> user+session
app.get("/oauth/wechat/callback", async (req,res)=>{
  try{
    const state = String(req.query.state||"");
    if(!state || state !== String(req.cookies.css_wx_state||"")) return res.status(400).send("bad state");
    const code = String(req.query.code||"");
    const c = providerConfig().wechat;
    if(!c.appid || !c.secret) return res.status(500).send("WeChat not configured");

    const tokenU = new URL("https://api.weixin.qq.com/sns/oauth2/access_token");
    tokenU.searchParams.set("appid", c.appid);
    tokenU.searchParams.set("secret", c.secret);
    tokenU.searchParams.set("code", code);
    tokenU.searchParams.set("grant_type", "authorization_code");

    const tok = await fetchJson(tokenU.toString(), { method:"GET" });
    if(tok.errcode) throw new Error(`WeChat token error ${tok.errcode}: ${tok.errmsg}`);
    const access_token = tok.access_token;
    const openid = tok.openid;

    const userU = new URL("https://api.weixin.qq.com/sns/userinfo");
    userU.searchParams.set("access_token", access_token);
    userU.searchParams.set("openid", openid);
    userU.searchParams.set("lang", "en");

    const wu = await fetchJson(userU.toString(), { method:"GET" });
    if(wu.errcode) throw new Error(`WeChat userinfo error ${wu.errcode}: ${wu.errmsg}`);

    // WeChat may not provide email; we store synthetic email-like label
    const nick = String(wu.nickname||"wechat_user");
    const avatar = String(wu.headimgurl||"");
    const pseudoEmail = ""; // keep empty; admin can still be google email

    const u = await upsertUser({
      provider:"wechat",
      providerUserId: String(wu.openid||openid||""),
      email: pseudoEmail,
      name: nick,
      avatarUrl: avatar
    });

    await createSession(res, u.id);
    return res.redirect(302, "/app");
  }catch(e){
    return res.status(500).send(String(e));
  }
});

// ---------- Works (soft delete + versioning) ----------
const STANDARD_PAYLOAD = {
  // Standard payload directory structure (client uses this)
  // work.payload_json should conform to:
  // {
  //   schemaVersion: 1,
  //   kind: "song"|"opera"|"video",
  //   title: "...",
  //   style: "...",
  //   lyric: { template:"jingdian_10", sections:[{key:"Verse 1", label:"[Verse 1: ...]", text:"..."}, ...], wiki:"[WIKI]..." },
  //   media: { coverImage:"/public/...", backgroundImage:"/public/...", audioSrc:"/public/...", videoSrc:"/public/..." },
  //   meta: { createdBy:"userId", language:"en", tags:[] }
  // }
};

function dayKeyUTC(){
  const d = new Date();
  const y = d.getUTCFullYear();
  const m = String(d.getUTCMonth()+1).padStart(2,"0");
  const dd = String(d.getUTCDate()).padStart(2,"0");
  return `${y}${m}${dd}`;
}

async function getPolicy(){
  const row = await get(`SELECT policy_json FROM plan_policy WHERE name=?`, ["default"]).catch(()=>null);
  return row ? JSON.parse(row.policy_json) : null;
}

async function getSubStatus(userId){
  const row = await get(`SELECT * FROM subscriptions WHERE user_id=?`, [userId]).catch(()=>null);
  if(!row) return { plan:"free", status:"none" };
  const st = String(row.status||"none");
  const now = nowMs();
  const trialEnds = Number(row.trial_ends_at||0);
  if(st==="active") return { plan:"creator", status:"active" };
  if(st==="trialing" && trialEnds>now) return { plan:"creator", status:"trialing" };
  return { plan:"free", status:st };
}

async function assertDailyLimit(userId){
  const policy = await getPolicy();
  const sub = await getSubStatus(userId);
  const plan = sub.plan;
  const lim = plan==="creator" ? (policy.creator?.daily_generate_limit ?? 9999) : (policy.free?.daily_generate_limit ?? 10);
  const key = dayKeyUTC();
  const row = await get(`SELECT * FROM usage_daily WHERE user_id=? AND day_yyyymmdd=?`, [userId, key]).catch(()=>null);
  if(!row){
    await run(`INSERT INTO usage_daily(id,user_id,day_yyyymmdd,gen_count,created_at,updated_at) VALUES(?,?,?,?,?,?)`,
      [uuid(), userId, key, 0, nowMs(), nowMs()]);
    return { ok:true, limit:lim, used:0 };
  }
  const used = Number(row.gen_count||0);
  if(used >= lim) return { ok:false, limit:lim, used };
  return { ok:true, limit:lim, used };
}

async function bumpDailyUse(userId){
  const key = dayKeyUTC();
  const row = await get(`SELECT * FROM usage_daily WHERE user_id=? AND day_yyyymmdd=?`, [userId, key]).catch(()=>null);
  if(!row){
    await run(`INSERT INTO usage_daily(id,user_id,day_yyyymmdd,gen_count,created_at,updated_at) VALUES(?,?,?,?,?,?)`,
      [uuid(), userId, key, 1, nowMs(), nowMs()]);
  }else{
    await run(`UPDATE usage_daily SET gen_count=gen_count+1, updated_at=? WHERE id=?`, [nowMs(), row.id]);
  }
}

app.get("/api/works", requireAuth, async (req,res)=>{
  const rows = await all(`SELECT * FROM works WHERE user_id=? AND deleted_at=0 ORDER BY updated_at DESC`, [req.user.id]);
  res.json({ ok:true, works: rows.map(r=>({ ...r, payload: JSON.parse(r.payload_json) })) });
});

app.post("/api/works", requireAuth, async (req,res)=>{
  const limit = await assertDailyLimit(req.user.id);
  if(!limit.ok) return res.status(402).json({ok:false, error:"daily_limit_reached", ...limit});

  const body = req.body || {};
  const kind = String(body.kind||"song");
  const title = String(body.title||"Untitled").slice(0,160);
  const style = String(body.style||"").slice(0,1000);

  const payload = body.payload || {
    schemaVersion: 1,
    kind, title, style,
    lyric: body.lyric || null,
    media: body.media || {},
    meta: { createdBy: req.user.id, language: body.language || "en", tags: body.tags || [] }
  };

  const id = uuid();
  const now = nowMs();
  await run(`INSERT INTO works(id,user_id,kind,title,style,payload_json,created_at,updated_at,deleted_at,version)
            VALUES(?,?,?,?,?,?,?,?,?,?)`,
            [id, req.user.id, kind, title, style, json(payload), now, now, 0, 1]);
  await run(`INSERT INTO work_versions(id,work_id,user_id,version,snapshot_json,created_at)
            VALUES(?,?,?,?,?,?)`, [uuid(), id, req.user.id, 1, json(payload), now]);
  await bumpDailyUse(req.user.id);

  const row = await get(`SELECT * FROM works WHERE id=?`, [id]);
  res.json({ ok:true, work: { ...row, payload } });
});

app.put("/api/works/:id", requireAuth, async (req,res)=>{
  const id = String(req.params.id||"");
  const row = await get(`SELECT * FROM works WHERE id=? AND user_id=?`, [id, req.user.id]).catch(()=>null);
  if(!row) return res.status(404).json({ok:false, error:"not_found"});
  if(Number(row.deleted_at||0)!==0) return res.status(409).json({ok:false, error:"deleted"});

  const body = req.body || {};
  const title = String(body.title ?? row.title).slice(0,160);
  const style = String(body.style ?? row.style).slice(0,1000);
  const payload = body.payload || JSON.parse(row.payload_json);

  const nextV = Number(row.version||1)+1;
  const now = nowMs();
  await run(`UPDATE works SET title=?, style=?, payload_json=?, updated_at=?, version=? WHERE id=?`,
    [title, style, json(payload), now, nextV, id]);
  await run(`INSERT INTO work_versions(id,work_id,user_id,version,snapshot_json,created_at)
            VALUES(?,?,?,?,?,?)`, [uuid(), id, req.user.id, nextV, json(payload), now]);

  const updated = await get(`SELECT * FROM works WHERE id=?`, [id]);
  res.json({ ok:true, work: { ...updated, payload } });
});

app.delete("/api/works/:id", requireAuth, async (req,res)=>{
  const id = String(req.params.id||"");
  const row = await get(`SELECT * FROM works WHERE id=? AND user_id=?`, [id, req.user.id]).catch(()=>null);
  if(!row) return res.status(404).json({ok:false, error:"not_found"});
  const now = nowMs();
  await run(`UPDATE works SET deleted_at=?, updated_at=? WHERE id=?`, [now, now, id]);
  res.json({ ok:true, softDeleted:true });
});

app.get("/api/works/:id/versions", requireAuth, async (req,res)=>{
  const id = String(req.params.id||"");
  const row = await get(`SELECT * FROM works WHERE id=? AND user_id=?`, [id, req.user.id]).catch(()=>null);
  if(!row) return res.status(404).json({ok:false, error:"not_found"});
  const rows = await all(`SELECT version, created_at FROM work_versions WHERE work_id=? ORDER BY version DESC`, [id]);
  res.json({ ok:true, versions: rows });
});

app.post("/api/works/:id/restore", requireAuth, async (req,res)=>{
  const id = String(req.params.id||"");
  const v = Number(req.body?.version||0);
  if(!v) return res.status(400).json({ok:false, error:"missing_version"});
  const row = await get(`SELECT * FROM works WHERE id=? AND user_id=?`, [id, req.user.id]).catch(()=>null);
  if(!row) return res.status(404).json({ok:false, error:"not_found"});
  const snap = await get(`SELECT * FROM work_versions WHERE work_id=? AND version=?`, [id, v]).catch(()=>null);
  if(!snap) return res.status(404).json({ok:false, error:"version_not_found"});

  const payload = JSON.parse(snap.snapshot_json);
  const nextV = Number(row.version||1)+1;
  const now = nowMs();
  await run(`UPDATE works SET payload_json=?, updated_at=?, version=?, deleted_at=0 WHERE id=?`,
    [json(payload), now, nextV, id]);
  await run(`INSERT INTO work_versions(id,work_id,user_id,version,snapshot_json,created_at)
            VALUES(?,?,?,?,?,?)`, [uuid(), id, req.user.id, nextV, json(payload), now]);

  const updated = await get(`SELECT * FROM works WHERE id=?`, [id]);
  res.json({ ok:true, work:{...updated, payload} });
});

// ---------- Admin: Panels Builder ----------
app.get("/api/admin/panels", requireAdmin, async (req,res)=>{
  const rows = await all(`SELECT * FROM panels WHERE owner_user_id=? AND deleted_at=0 ORDER BY order_index ASC, updated_at DESC`, [req.user.id]);
  res.json({ ok:true, panels: rows.map(r=>({ ...r, title_i18n: JSON.parse(r.title_i18n_json), schema: JSON.parse(r.schema_json) })) });
});
app.post("/api/admin/panels", requireAdmin, async (req,res)=>{
  const b = req.body||{};
  const key = String(b.key||"custom").slice(0,64);
  const type = String(b.type||"page").slice(0,16);
  const title_i18n = b.title_i18n || { en: key };
  const schema = b.schema || {};
  const enabled = b.enabled===0 ? 0 : 1;
  const order_index = Number(b.order_index||0);
  const id = uuid();
  const now = nowMs();
  await run(`INSERT INTO panels(id,owner_user_id,key,type,title_i18n_json,schema_json,enabled,order_index,created_at,updated_at,deleted_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?)`,
            [id, req.user.id, key, type, json(title_i18n), json(schema), enabled, order_index, now, now, 0]);
  res.json({ ok:true, id });
});
app.put("/api/admin/panels/:id", requireAdmin, async (req,res)=>{
  const id = String(req.params.id||"");
  const b = req.body||{};
  const row = await get(`SELECT * FROM panels WHERE id=? AND owner_user_id=? AND deleted_at=0`, [id, req.user.id]).catch(()=>null);
  if(!row) return res.status(404).json({ok:false,error:"not_found"});
  const key = String(b.key ?? row.key).slice(0,64);
  const type = String(b.type ?? row.type).slice(0,16);
  const title_i18n = b.title_i18n || JSON.parse(row.title_i18n_json);
  const schema = b.schema || JSON.parse(row.schema_json);
  const enabled = (b.enabled===0) ? 0 : (b.enabled===1 ? 1 : Number(row.enabled));
  const order_index = (b.order_index!==undefined) ? Number(b.order_index) : Number(row.order_index);
  const now = nowMs();
  await run(`UPDATE panels SET key=?, type=?, title_i18n_json=?, schema_json=?, enabled=?, order_index=?, updated_at=? WHERE id=?`,
    [key, type, json(title_i18n), json(schema), enabled, order_index, now, id]);
  res.json({ ok:true });
});
app.delete("/api/admin/panels/:id", requireAdmin, async (req,res)=>{
  const id = String(req.params.id||"");
  const now = nowMs();
  await run(`UPDATE panels SET deleted_at=?, updated_at=? WHERE id=? AND owner_user_id=?`, [now, now, id, req.user.id]);
  res.json({ ok:true, deleted:true });
});

// ---------- Admin: Announcements ----------
app.get("/api/announcements/active", async (req,res)=>{
  const now = nowMs();
  const rows = await all(`SELECT * FROM announcements WHERE enabled=1 AND starts_at<=? AND ends_at>=? ORDER BY updated_at DESC`, [now, now]);
  res.json({ ok:true, announcements: rows.map(r=>({ id:r.id, content_i18n: JSON.parse(r.content_i18n_json), ends_at:r.ends_at })) });
});
app.post("/api/admin/announcements", requireAdmin, async (req,res)=>{
  const b = req.body||{};
  const content_i18n = b.content_i18n || { en: String(b.content||"") };
  const starts_at = Number(b.starts_at || nowMs());
  const ends_at = Number(b.ends_at || (nowMs() + 3*24*3600*1000)); // default 3 days
  const enabled = b.enabled===0 ? 0 : 1;
  const id = uuid();
  const now = nowMs();
  await run(`INSERT INTO announcements(id,owner_user_id,content_i18n_json,starts_at,ends_at,enabled,created_at,updated_at)
            VALUES(?,?,?,?,?,?,?,?)`,
            [id, req.user.id, json(content_i18n), starts_at, ends_at, enabled, now, now]);
  res.json({ ok:true, id });
});

// ---------- Stripe checkout ----------
app.post("/api/stripe/create-checkout-session", requireAuth, async (req,res)=>{
  try{
    if(!STRIPE_SECRET_KEY || !STRIPE_PRICE_CREATOR) return res.status(400).json({ok:false,error:"stripe_not_configured"});
    const Stripe = require("stripe");
    const stripe = Stripe(STRIPE_SECRET_KEY);

    const success = appUrl("/app?checkout=success");
    const cancel = appUrl("/app?checkout=cancel");

    const sess = await stripe.checkout.sessions.create({
      mode: "subscription",
      line_items: [{ price: STRIPE_PRICE_CREATOR, quantity: 1 }],
      success_url: success,
      cancel_url: cancel,
      client_reference_id: req.user.id,
      customer_email: req.user.email || undefined
    });
    res.json({ ok:true, url: sess.url });
  }catch(e){
    res.status(500).json({ok:false,error:String(e)});
  }
});

// ---------- Listen ----------
app.listen(PORT, "127.0.0.1", async ()=>{
  await migrate();
  console.log(`[cssstudio] listening on http://127.0.0.1:${PORT}`);
});
EOF

# ---------------------------
# 7) public frontend
# ---------------------------
log "Writing ${PUBLIC}/index.html ..."
cat > "${PUBLIC}/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1"/>
  <title>CSS Studio</title>
  <link rel="stylesheet" href="/public/styles.css"/>
</head>
<body>
  <div id="app"></div>
  <script src="/public/app.js"></script>
</body>
</html>
EOF

log "Writing ${PUBLIC}/styles.css ..."
cat > "${PUBLIC}/styles.css" <<'EOF'
:root{
  --bg:#050a06;
  --fg:#eafff0;
  --muted:#8bcf9a;
  --green:#00ff3a;
  --glass-alpha:0.22;
  --glass-blur:18px;
  --glass-border:0.35;
  --aura-base:18px;
  --aura-boost:2.8;
  --logo-desktop-frac:0.20; /* 1/5 */
  --logo-mobile-frac:0.33;  /* 1/3 */
}

*{ box-sizing:border-box; }
html,body{ height:100%; }
body{
  margin:0;
  background: radial-gradient(1200px 600px at 50% 20%, rgba(0,255,58,0.14), transparent 55%),
              radial-gradient(1000px 900px at 20% 80%, rgba(0,255,58,0.06), transparent 60%),
              var(--bg);
  color:var(--fg);
  font-family: ui-sans-serif, system-ui, -apple-system, Segoe UI, Roboto, Helvetica, Arial;
  overflow-x:hidden;
}

a{ color:inherit; }

#app{
  min-height:100%;
  display:flex;
  flex-direction:column;
}

.topbar{
  position:fixed; top:0; left:0; right:0;
  display:flex; align-items:center; justify-content:space-between;
  padding:14px 16px;
  z-index:40;
  pointer-events:none;
}
.topbar .menuBtn, .topbar .userBtn, .topbar .langBtn{
  pointer-events:auto;
}

.pill{
  border-radius:999px;
  padding:10px 14px;
  border:1px solid rgba(255,255,255,0.15);
  background: rgba(255,255,255,0.06);
  backdrop-filter: blur(10px) saturate(1.2);
  -webkit-backdrop-filter: blur(10px) saturate(1.2);
  color:var(--fg);
  cursor:pointer;
}

.drop{
  position:fixed;
  top:58px;
  left:16px;
  width:min(360px, calc(100vw - 32px));
  z-index:50;
  border-radius:18px;
  overflow:hidden;
  border:1px solid rgba(255,255,255,0.16);
  background: rgba(255,255,255,0.06);
  backdrop-filter: blur(16px) saturate(1.3);
  -webkit-backdrop-filter: blur(16px) saturate(1.3);
  box-shadow: 0 18px 60px rgba(0,0,0,0.55);
}
.drop.hidden{ display:none; }
.drop .item{
  padding:12px 14px;
  border-bottom:1px solid rgba(255,255,255,0.10);
  cursor:pointer;
}
.drop .item:hover{ background: rgba(0,255,58,0.10); }
.drop .item:last-child{ border-bottom:none; }

.stage{
  flex:1;
  display:flex;
  align-items:center;
  justify-content:center;
  padding:88px 16px 22px;
}

.panel{
  width:min(980px, calc(100vw - 32px));
  border-radius:26px;
  position:relative;
  padding:18px;
  border:1px solid rgba(255,255,255,0.14);
  background: rgba(255,255,255,0.05);
  backdrop-filter: blur(16px) saturate(1.4);
  -webkit-backdrop-filter: blur(16px) saturate(1.4);
  box-shadow: 0 18px 60px rgba(0,0,0,0.55);
}

/* Ensure panels are centered, not covered */
.panelTitle{
  font-size:14px;
  color: rgba(234,255,240,0.85);
  margin-bottom:10px;
}

.grid{
  display:grid;
  grid-template-columns: 1fr;
  gap:10px;
}

.row{
  display:flex;
  gap:10px;
  flex-wrap:wrap;
}

.input, textarea{
  width:100%;
  border-radius:14px;
  padding:12px 12px;
  border:1px solid rgba(255,255,255,0.12);
  background: rgba(0,0,0,0.22);
  color: var(--fg);
  outline:none;
}
textarea{ min-height:90px; resize:vertical; }

.btn{
  border-radius:14px;
  padding:12px 14px;
  border:1px solid rgba(255,255,255,0.14);
  background: rgba(0,255,58,0.10);
  color: var(--fg);
  cursor:pointer;
}
.btn:hover{ background: rgba(0,255,58,0.16); }

.centerHero{
  display:flex;
  flex-direction:column;
  align-items:center;
  justify-content:center;
  gap:14px;
  padding:18px 0 6px;
}

.logoWrap{
  position:relative;
  width: min(520px, 60vw);
}
@media (max-width: 720px){
  .logoWrap{ width: calc(100vw * var(--logo-mobile-frac)); }
}
@media (min-width: 721px){
  .logoWrap{ width: calc(100vw * var(--logo-desktop-frac)); }
}

/* Glass + aura */
.css-glass{
  border-radius: 999px;
  position:relative;
  background: rgba(255,255,255,var(--glass-alpha));
  backdrop-filter: blur(var(--glass-blur)) saturate(1.4);
  -webkit-backdrop-filter: blur(var(--glass-blur)) saturate(1.4);
  border: 1px solid rgba(255,255,255,var(--glass-border));
  box-shadow:
    inset 0 1px 0 rgba(255,255,255,0.55),
    inset 0 -1px 0 rgba(0,0,0,0.18);
  padding: 20px 22px;
  text-align:center;
}
.css-glass::before{
  content:"";
  position:absolute; inset:0;
  border-radius: inherit;
  background:
    radial-gradient(120% 80% at 20% 10%, rgba(255,255,255,0.55), transparent 55%),
    radial-gradient(120% 80% at 80% 90%, rgba(255,255,255,0.20), transparent 55%),
    conic-gradient(from 180deg, rgba(255,255,255,0.10), transparent, rgba(255,255,255,0.08));
  mix-blend-mode: screen;
  pointer-events:none;
  opacity: 0.55;
}

.logoAura{
  --amp: 0;
  filter:
    drop-shadow(0 0 calc(var(--aura-base) + 34px * var(--amp) * var(--aura-boost)) rgba(0,255,58,0.60))
    drop-shadow(0 0 calc(10px + 16px * var(--amp)) rgba(0,255,58,0.38));
  transition: filter 55ms linear;
}

.logoMain{
  font-weight: 800;
  letter-spacing: 0.12em;
  font-size: clamp(26px, 4.0vw, 44px);
}
.logoSub{
  margin-top: 6px;
  font-weight: 700;
  letter-spacing: 0.26em;
  opacity: 0.9;
  font-size: clamp(12px, 1.4vw, 15px);
}

.noticeDock{
  position:fixed;
  right:14px;
  bottom:14px;
  width:min(360px, calc(100vw - 28px));
  z-index:60;
}
.noticeCard{
  border-radius:18px;
  overflow:hidden;
  border:1px solid rgba(255,255,255,0.16);
  background: rgba(255,255,255,0.06);
  backdrop-filter: blur(16px) saturate(1.3);
  -webkit-backdrop-filter: blur(16px) saturate(1.3);
  box-shadow: 0 18px 60px rgba(0,0,0,0.55);
  padding:12px 12px;
}
.noticeTitle{ font-weight:800; letter-spacing:0.06em; color: rgba(0,255,58,0.9); }
.noticeText{ margin-top:6px; color: rgba(234,255,240,0.88); font-size:13px; line-height:1.35; }
.noticeMeta{ margin-top:8px; opacity:0.75; font-size:12px; display:flex; justify-content:space-between; }
EOF

log "Writing ${PUBLIC}/app.js ..."
cat > "${PUBLIC}/app.js" <<'EOF'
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
EOF

# ---------------------------
# 8) systemd service + helpers
# ---------------------------
log "Writing systemd service ${SVC} ..."
cat > "${SVC}" <<EOF
[Unit]
Description=CSS Studio (cssstudio.app)
After=network.target

[Service]
Type=simple
User=www-data
WorkingDirectory=${WEB}
EnvironmentFile=${ENV_FILE}
ExecStartPre=/bin/sh -lc 'pids="\$(/usr/sbin/ss -lptn "sport = :3000" 2>/dev/null | sed -n "s/.*pid=\\([0-9]\\+\\).*/\\1/p" | sort -u)"; if [ -n "\$pids" ]; then echo "[cssstudio] killing pids on :3000 => \$pids"; kill -TERM \$pids 2>/dev/null || true; sleep 1; kill -KILL \$pids 2>/dev/null || true; fi'
ExecStart=/usr/bin/node ${WEB}/server.cjs
Restart=always
RestartSec=2
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

# helper commands (no sudo required; if needs, will print hint)
log "Writing helper commands cssstudio-start/stop/restart/status ..."
cat > /usr/local/bin/cssstudio-start <<'EOF'
#!/usr/bin/env bash
if systemctl start cssstudio 2>/dev/null; then
  echo "[cssstudio] started"
else
  echo "Need sudo: sudo systemctl start cssstudio"
fi
EOF
cat > /usr/local/bin/cssstudio-stop <<'EOF'
#!/usr/bin/env bash
if systemctl stop cssstudio 2>/dev/null; then
  echo "[cssstudio] stopped"
else
  echo "Need sudo: sudo systemctl stop cssstudio"
fi
EOF
cat > /usr/local/bin/cssstudio-restart <<'EOF'
#!/usr/bin/env bash
if systemctl restart cssstudio 2>/dev/null; then
  echo "[cssstudio] restarted"
else
  echo "Need sudo: sudo systemctl restart cssstudio"
fi
EOF
cat > /usr/local/bin/cssstudio-status <<'EOF'
#!/usr/bin/env bash
systemctl status cssstudio --no-pager -l || true
EOF
chmod +x /usr/local/bin/cssstudio-start /usr/local/bin/cssstudio-stop /usr/local/bin/cssstudio-restart /usr/local/bin/cssstudio-status

systemctl daemon-reload
systemctl enable cssstudio >/dev/null 2>&1 || true

# ---------------------------
# 9) nginx config (idempotent, avoid conflicts)
# ---------------------------
# We will:
#  - write our own /etc/nginx/sites-available/cssstudio
#  - ensure only this is enabled for cssstudio.app
#  - NOT run certbot automatically (you already have certs); but support 443 if cert exists
log "Writing nginx site ${NGINX_AVAIL} ..."
cat > "${NGINX_AVAIL}" <<'EOF'
# CSS Studio nginx (generated)
map $http_upgrade $connection_upgrade { default upgrade; '' close; }

server {
  listen 80;
  server_name cssstudio.app www.cssstudio.app;

  location / {
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Host $host;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $connection_upgrade;
  }
}
EOF

# If cert exists, add 443 server block
if [ -f /etc/letsencrypt/live/cssstudio.app/fullchain.pem ] && [ -f /etc/letsencrypt/live/cssstudio.app/privkey.pem ]; then
  log "LetsEncrypt cert detected; enabling 443 block ..."
  cat >> "${NGINX_AVAIL}" <<'EOF'

server {
  listen 443 ssl http2;
  server_name cssstudio.app www.cssstudio.app;

  ssl_certificate /etc/letsencrypt/live/cssstudio.app/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/cssstudio.app/privkey.pem;

  location / {
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Host $host;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $connection_upgrade;
  }
}
EOF
else
  log "No cert found for 443; HTTPS may fail until cert installed."
fi

# Disable other cssstudio.app server blocks in sites-enabled (best effort)
if [ -d /etc/nginx/sites-enabled ]; then
  for f in /etc/nginx/sites-enabled/*; do
    [ -e "$f" ] || continue
    # Keep our own symlink/ file
    if [ "$(readlink -f "$f")" = "$(readlink -f "${NGINX_EN}")" ]; then
      continue
    fi
    # If file references cssstudio.app, disable it
    if grep -qE 'server_name\s+cssstudio\.app' "$f" 2>/dev/null; then
      log "Disabling conflicting nginx site: $f"
      rm -f "$f" || true
    fi
  done
fi

ln -sf "${NGINX_AVAIL}" "${NGINX_EN}"

if need_cmd nginx; then
  nginx -t
  systemctl reload nginx || systemctl restart nginx || true
else
  log "WARNING: nginx not found; please install nginx and enable reverse proxy."
fi

# ---------------------------
# 10) permissions
# ---------------------------
chown -R www-data:www-data "${APP_ROOT}" || true
chmod 755 "${APP_ROOT}" "${WEB}" "${PUBLIC}" "${DATA}" || true
chmod 644 "${WEB}/server.cjs" "${PUBLIC}/index.html" "${PUBLIC}/styles.css" "${PUBLIC}/app.js" || true

# ---------------------------
# 11) start at end (as requested)
# ---------------------------
log "Starting cssstudio via cssstudio-start ..."
if need_cmd cssstudio-start; then cssstudio-start || true; fi
systemctl restart cssstudio || true

log "DONE."
log "Try:"
log "  cssstudio-status"
log "  curl -sS http://127.0.0.1:3000/api/health"
log "  curl -sS http://cssstudio.app/api/health"
log "  curl -sS https://cssstudio.app/api/health  (if cert exists)"
log "  open https://cssstudio.app  (home redirects to /app)"