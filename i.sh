#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# CSS Studio v2 "母脚本"（一键部署 + 迁移）
# - 幂等：可重复执行，始终覆盖生成站点文件/配置
# - 开头 stop，结尾 start
# - 只依赖：node + npm + nginx（缺哪个就尽量提示，不硬装）
# - 解决：/public 静态 404、nginx 重复 server_name、node-fetch 缺失
# - 迁移：支持把旧服务器打包的 tgz 直接恢复（DB/数据优先不覆盖）
# ============================================================

LOG(){ echo "[cssstudio_script] $*"; }
ERR(){ echo "[cssstudio_script][ERROR] $*" >&2; }

ROOT="/var/www/cssstudio"
WEB="${ROOT}/web"
PUB="${WEB}/public"
DATA="${WEB}/data"
ENV_DIR="/etc/cssstudio"
ENV_FILE="${ENV_DIR}/cssstudio.env"
SYSTEMD_UNIT="/etc/systemd/system/cssstudio.service"
NG_AVAILABLE="/etc/nginx/sites-available/cssstudio.app"
NG_ENABLED="/etc/nginx/sites-enabled/cssstudio.app"

DOMAIN="${CSS_DOMAIN:-cssstudio.app}"
LISTEN_ADDR="${CSS_LISTEN_ADDR:-127.0.0.1}"
PORT="${PORT:-3000}"

# 迁移包（可选）：放在服务器 /var/www/cssstudio/migrate.tgz 或通过环境变量指定
MIGRATE_TGZ_DEFAULT="${ROOT}/migrate.tgz"
MIGRATE_TGZ="${CSS_MIGRATE_TGZ:-$MIGRATE_TGZ_DEFAULT}"

# 管理员邮箱（用于公告/高级设置权限）
ADMIN_EMAIL_DEFAULT="jingdudc@gmail.com"
ADMIN_EMAIL="${CSS_ADMIN_EMAIL:-$ADMIN_EMAIL_DEFAULT}"

need_cmd(){
  command -v "$1" >/dev/null 2>&1 || { ERR "Missing command: $1"; return 1; }
}

safe_mkdir(){
  mkdir -p "$1"
  chmod 755 "$1" 2>/dev/null || true
}

write_file(){
  local path="$1"; shift
  safe_mkdir "$(dirname "$path")"
  cat >"$path" <<'EOF'
EOF
  # overwrite with stdin
  cat >"$path"
}

stop_service(){
  LOG "Stopping via cssstudio-stop / systemd ..."
  if command -v cssstudio-stop >/dev/null 2>&1; then
    cssstudio-stop || true
  fi
  if systemctl list-unit-files | grep -qE '^cssstudio\.service'; then
    sudo systemctl stop cssstudio >/dev/null 2>&1 || true
  fi
  # hard free port just in case
  if command -v ss >/dev/null 2>&1; then
    local pids
    pids="$(/usr/sbin/ss -lptn "sport = :${PORT}" 2>/dev/null | sed -n 's/.*pid=\([0-9]\+\).*/\1/p' | sort -u | tr '\n' ' ')"
    if [ -n "${pids// /}" ]; then
      LOG "Killing pids on :${PORT} => ${pids}"
      sudo kill -TERM $pids 2>/dev/null || true
      sleep 1
      sudo kill -KILL $pids 2>/dev/null || true
    fi
  fi
}

start_service(){
  LOG "Starting via systemd + cssstudio-start ..."
  sudo systemctl daemon-reload
  sudo systemctl enable cssstudio >/dev/null 2>&1 || true
  sudo systemctl restart cssstudio
  if command -v cssstudio-start >/dev/null 2>&1; then
    cssstudio-start || true
  fi
}

write_helpers(){
  LOG "Writing helper commands: cssstudio-start/stop/restart/status ..."
  sudo tee /usr/local/bin/cssstudio-start >/dev/null <<'SH'
#!/usr/bin/env bash
set -e
sudo systemctl start cssstudio
echo "ok"
SH
  sudo tee /usr/local/bin/cssstudio-stop >/dev/null <<'SH'
#!/usr/bin/env bash
set -e
sudo systemctl stop cssstudio || true
echo "ok"
SH
  sudo tee /usr/local/bin/cssstudio-restart >/dev/null <<'SH'
#!/usr/bin/env bash
set -e
sudo systemctl restart cssstudio
echo "ok"
SH
  sudo tee /usr/local/bin/cssstudio-status >/dev/null <<'SH'
#!/usr/bin/env bash
set -e
systemctl status cssstudio --no-pager -l | sed -n '1,120p'
SH
  sudo chmod +x /usr/local/bin/cssstudio-start /usr/local/bin/cssstudio-stop /usr/local/bin/cssstudio-restart /usr/local/bin/cssstudio-status
}

write_env(){
  LOG "Ensuring env file at ${ENV_FILE} (idempotent, will NOT overwrite existing values) ..."
  sudo mkdir -p "$ENV_DIR"
  sudo touch "$ENV_FILE"
  sudo chmod 600 "$ENV_FILE" || true

  # append-only defaults
  add_kv(){
    local k="$1" v="$2"
    if ! sudo grep -qE "^${k}=" "$ENV_FILE"; then
      echo "${k}=${v}" | sudo tee -a "$ENV_FILE" >/dev/null
    fi
  }

  add_kv "PORT" "${PORT}"
  add_kv "CSS_DOMAIN" "${DOMAIN}"
  add_kv "CSS_BASE_URL" "https://${DOMAIN}"
  add_kv "CSS_ADMIN_EMAIL" "${ADMIN_EMAIL}"
  add_kv "CSS_SESSION_SECRET" "change-me-please"
  add_kv "CSS_WECHAT_MODE" "qrconnect"
  add_kv "CSS_FREE_DAILY_SONGS" "10"
  add_kv "CSS_CREATOR_TRIAL_DAYS" "90"
  add_kv "CSS_CREATOR_PRICE_USD" "0.99"
  # (OPENAI / STRIPE / OAUTH keys 由你自己在 env 里填真实值，这里不写)
}

maybe_restore_migration(){
  # 迁移原则：
  # - 如果 MIGRATE_TGZ 存在：解包到 /var/www/cssstudio/.migrate_stage
  # - 只在“目标 DB 不存在”时恢复 DB（避免覆盖你新站已产生的数据）
  # - 附加：恢复 public/assets / uploads（如存在且目标不存在）
  if [ -f "$MIGRATE_TGZ" ]; then
    LOG "Migration package found: $MIGRATE_TGZ"
    local STAGE="${ROOT}/.migrate_stage"
    rm -rf "$STAGE"
    mkdir -p "$STAGE"
    tar -xzf "$MIGRATE_TGZ" -C "$STAGE" || { ERR "Failed to extract migrate tgz"; return 0; }

    local SRC_DB=""
    if [ -f "${STAGE}/web/data/cssstudio.sqlite" ]; then
      SRC_DB="${STAGE}/web/data/cssstudio.sqlite"
    elif [ -f "${STAGE}/data/cssstudio.sqlite" ]; then
      SRC_DB="${STAGE}/data/cssstudio.sqlite"
    fi

    if [ -n "$SRC_DB" ]; then
      if [ ! -f "${DATA}/cssstudio.sqlite" ]; then
        LOG "Restoring DB from migration (target missing) ..."
        mkdir -p "$DATA"
        cp -a "$SRC_DB" "${DATA}/cssstudio.sqlite"
        chmod 664 "${DATA}/cssstudio.sqlite" 2>/dev/null || true
      else
        LOG "DB already exists, skip restore to avoid overwrite."
      fi
    else
      LOG "No sqlite DB found inside migration package, skip DB restore."
    fi

    # restore optional assets if exist
    if [ -d "${STAGE}/web/public/assets" ] && [ ! -d "${PUB}/assets" ]; then
      LOG "Restoring public/assets ..."
      mkdir -p "${PUB}"
      cp -a "${STAGE}/web/public/assets" "${PUB}/assets"
    fi

    rm -rf "$STAGE" || true
  else
    LOG "No migration package at ${MIGRATE_TGZ} (ok)."
  fi
}

write_package_json(){
  LOG "Writing ${WEB}/package.json ..."
  mkdir -p "$WEB"
  cat > "${WEB}/package.json" <<'JSON'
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
JSON
}

npm_install(){
  LOG "Installing node deps (npm install) ..."
  need_cmd node || { ERR "node missing. Install Node.js 20+ first."; exit 1; }
  need_cmd npm || { ERR "npm missing. Install npm first."; exit 1; }

  (cd "$WEB" && npm install --omit=dev --no-audit --no-fund) || {
    ERR "npm install failed. If this server has restricted network, install deps manually."
    exit 1
  }
}

write_server(){
  LOG "Writing ${WEB}/server.cjs ..."
  cat > "${WEB}/server.cjs" <<'JS'
/* CSS Studio server.cjs - stable minimal full-stack core
   - static: /public/*
   - pages: / -> index.html, /app/ -> app.html
   - api: /api/health, /api/me, /api/logout, /api/works CRUD (soft delete + version), /api/announcement
   - oauth endpoints placeholders (google/github/facebook/wechat callback skeletons are present)
   - sessions in sqlite
*/
'use strict';

const path = require('path');
const fs = require('fs');
const crypto = require('crypto');
const express = require('express');
const cookieParser = require('cookie-parser');
const fetch = require('node-fetch');
const sqlite3 = require('sqlite3').verbose();

const PORT = process.env.PORT ? Number(process.env.PORT) : 3000;
const LISTEN_ADDR = process.env.CSS_LISTEN_ADDR || '127.0.0.1';
const DOMAIN = process.env.CSS_DOMAIN || 'cssstudio.app';
const BASE_URL = process.env.CSS_BASE_URL || `https://${DOMAIN}`;
const ADMIN_EMAIL = (process.env.CSS_ADMIN_EMAIL || 'jingdudc@gmail.com').trim().toLowerCase();

const SESSION_SECRET = process.env.CSS_SESSION_SECRET || 'change-me-please';
const COOKIE_NAME = 'css_session';
const COOKIE_OPTS = {
  httpOnly: true,
  sameSite: 'Lax',
  secure: true,
  path: '/',
  maxAge: 1000 * 60 * 60 * 24 * 30
};

const WEB_DIR = __dirname;
const PUBLIC_DIR = path.join(WEB_DIR, 'public');
const DATA_DIR = path.join(WEB_DIR, 'data');
const DB_PATH = path.join(DATA_DIR, 'cssstudio.sqlite');

fs.mkdirSync(DATA_DIR, { recursive: true });

const db = new sqlite3.Database(DB_PATH);
db.serialize(() => {
  db.run(`PRAGMA journal_mode=WAL;`);
  db.run(`CREATE TABLE IF NOT EXISTS users(
    id TEXT PRIMARY KEY,
    email TEXT,
    name TEXT,
    avatar TEXT,
    provider TEXT,
    provider_id TEXT,
    created_at INTEGER,
    updated_at INTEGER
  );`);
  db.run(`CREATE UNIQUE INDEX IF NOT EXISTS users_provider_idx ON users(provider, provider_id);`);
  db.run(`CREATE UNIQUE INDEX IF NOT EXISTS users_email_idx ON users(email);`);

  db.run(`CREATE TABLE IF NOT EXISTS sessions(
    token TEXT PRIMARY KEY,
    user_id TEXT,
    created_at INTEGER,
    expires_at INTEGER
  );`);
  db.run(`CREATE INDEX IF NOT EXISTS sessions_user_idx ON sessions(user_id);`);

  // Works + versions (soft delete)
  db.run(`CREATE TABLE IF NOT EXISTS works(
    id TEXT PRIMARY KEY,
    owner_user_id TEXT,
    title TEXT,
    kind TEXT,              -- song/opera/video/audio
    is_deleted INTEGER DEFAULT 0,
    created_at INTEGER,
    updated_at INTEGER
  );`);
  db.run(`CREATE INDEX IF NOT EXISTS works_owner_idx ON works(owner_user_id);`);

  db.run(`CREATE TABLE IF NOT EXISTS work_versions(
    id TEXT PRIMARY KEY,
    work_id TEXT,
    version INTEGER,
    payload_json TEXT,      -- your payload standard lives here
    created_at INTEGER
  );`);
  db.run(`CREATE INDEX IF NOT EXISTS work_versions_work_idx ON work_versions(work_id);`);

  db.run(`CREATE TABLE IF NOT EXISTS announcements(
    id TEXT PRIMARY KEY,
    message TEXT,
    starts_at INTEGER,
    ends_at INTEGER,
    is_enabled INTEGER DEFAULT 1,
    created_at INTEGER,
    updated_at INTEGER
  );`);

  // Subscription state cache (Stripe webhook updates it)
  db.run(`CREATE TABLE IF NOT EXISTS subscriptions(
    id TEXT PRIMARY KEY,
    user_id TEXT,
    stripe_customer_id TEXT,
    stripe_subscription_id TEXT,
    plan TEXT,              -- free/creator
    status TEXT,            -- active/trialing/canceled/past_due
    current_period_end INTEGER,
    created_at INTEGER,
    updated_at INTEGER
  );`);
  db.run(`CREATE UNIQUE INDEX IF NOT EXISTS subscriptions_user_idx ON subscriptions(user_id);`);
});

function now() { return Date.now(); }
function uid(prefix='') { return prefix + crypto.randomBytes(16).toString('hex'); }
function hmac(input) {
  return crypto.createHmac('sha256', SESSION_SECRET).update(input).digest('hex');
}
function makeToken() {
  const raw = uid('t_') + '.' + uid('');
  return raw + '.' + hmac(raw).slice(0, 16);
}

function dbGet(sql, params=[]) {
  return new Promise((res, rej) => db.get(sql, params, (e, r) => e ? rej(e) : res(r)));
}
function dbAll(sql, params=[]) {
  return new Promise((res, rej) => db.all(sql, params, (e, r) => e ? rej(e) : res(r)));
}
function dbRun(sql, params=[]) {
  return new Promise((res, rej) => db.run(sql, params, function(e){ e ? rej(e) : res(this); }));
}

async function getSession(req) {
  const token = req.cookies[COOKIE_NAME];
  if (!token) return null;
  const s = await dbGet(`SELECT token,user_id,expires_at FROM sessions WHERE token=?`, [token]).catch(()=>null);
  if (!s) return null;
  if (s.expires_at && s.expires_at < now()) {
    await dbRun(`DELETE FROM sessions WHERE token=?`, [token]).catch(()=>{});
    return null;
  }
  const u = await dbGet(`SELECT id,email,name,avatar,provider FROM users WHERE id=?`, [s.user_id]).catch(()=>null);
  if (!u) return null;
  return { token: s.token, user: u };
}

async function requireUser(req, res) {
  const sess = await getSession(req);
  if (!sess) { res.status(401).json({ ok:false, error:'not_logged_in' }); return null; }
  return sess.user;
}

async function isAdmin(user) {
  const email = String(user.email || '').trim().toLowerCase();
  return email && email === ADMIN_EMAIL;
}

const app = express();
app.disable('x-powered-by');

app.use(cookieParser());
app.use(express.json({ limit: '1mb' }));
app.use(express.urlencoded({ extended: true }));

// Static: /public/*
app.use('/public', express.static(PUBLIC_DIR, { maxAge: '1h', etag: true }));

// Pages
app.get('/', (req, res) => res.sendFile(path.join(PUBLIC_DIR, 'index.html')));
app.get('/app', (req, res) => res.redirect(301, '/app/'));
app.get('/app/', (req, res) => res.sendFile(path.join(PUBLIC_DIR, 'app.html')));

// Health
app.get('/api/health', (req, res) => res.json({ ok:true, ts: new Date().toISOString() }));

// Who am I
app.get('/api/me', async (req, res) => {
  const sess = await getSession(req);
  res.json({
    ok:true,
    loggedIn: !!sess,
    user: sess ? sess.user : null,
    adminEmail: ADMIN_EMAIL
  });
});

// Dummy login (for development / emergency)
app.post('/api/login_dummy', async (req, res) => {
  const email = String(req.body.email || '').trim().toLowerCase();
  if (!email) return res.status(400).json({ ok:false, error:'missing_email' });

  const userId = uid('u_');
  const ts = now();
  let user = await dbGet(`SELECT * FROM users WHERE email=?`, [email]).catch(()=>null);
  if (!user) {
    await dbRun(`INSERT INTO users(id,email,name,avatar,provider,provider_id,created_at,updated_at)
      VALUES(?,?,?,?,?,?,?,?)`,
      [userId, email, email.split('@')[0], '', 'dummy', email, ts, ts]
    );
    user = await dbGet(`SELECT id,email,name,avatar,provider FROM users WHERE email=?`, [email]);
  }
  const token = makeToken();
  await dbRun(`INSERT INTO sessions(token,user_id,created_at,expires_at) VALUES(?,?,?,?)`,
    [token, user.id, ts, ts + 1000*60*60*24*30]
  );
  res.cookie(COOKIE_NAME, token, COOKIE_OPTS);
  res.json({ ok:true, user });
});

app.get('/api/logout', async (req, res) => {
  const token = req.cookies[COOKIE_NAME];
  if (token) await dbRun(`DELETE FROM sessions WHERE token=?`, [token]).catch(()=>{});
  res.clearCookie(COOKIE_NAME, { path:'/' });
  res.json({ ok:true });
});

// Announcement (admin)
app.get('/api/announcement', async (req, res) => {
  const t = now();
  const row = await dbGet(
    `SELECT * FROM announcements
     WHERE is_enabled=1 AND (starts_at IS NULL OR starts_at<=?) AND (ends_at IS NULL OR ends_at>=?)
     ORDER BY updated_at DESC LIMIT 1`, [t, t]
  ).catch(()=>null);
  res.json({ ok:true, announcement: row || null });
});

app.post('/api/announcement', async (req, res) => {
  const user = await requireUser(req, res); if (!user) return;
  if (!(await isAdmin(user))) return res.status(403).json({ ok:false, error:'not_admin' });

  const message = String(req.body.message || '').trim();
  const is_enabled = req.body.is_enabled ? 1 : 0;
  const starts_at = req.body.starts_at ? Number(req.body.starts_at) : null;
  const ends_at = req.body.ends_at ? Number(req.body.ends_at) : null;

  const id = uid('ann_');
  const ts = now();
  await dbRun(`INSERT INTO announcements(id,message,starts_at,ends_at,is_enabled,created_at,updated_at)
    VALUES(?,?,?,?,?,?,?)`,
    [id, message, starts_at, ends_at, is_enabled, ts, ts]
  );
  res.json({ ok:true, id });
});

// Works (soft delete + versions)
app.get('/api/works', async (req, res) => {
  const user = await requireUser(req, res); if (!user) return;
  const rows = await dbAll(
    `SELECT id,title,kind,is_deleted,created_at,updated_at
     FROM works WHERE owner_user_id=? ORDER BY updated_at DESC LIMIT 200`,
    [user.id]
  ).catch(()=>[]);
  res.json({ ok:true, works: rows });
});

app.get('/api/works/:id', async (req, res) => {
  const user = await requireUser(req, res); if (!user) return;
  const id = String(req.params.id);
  const w = await dbGet(`SELECT * FROM works WHERE id=? AND owner_user_id=?`, [id, user.id]).catch(()=>null);
  if (!w) return res.status(404).json({ ok:false, error:'not_found' });
  const v = await dbGet(
    `SELECT payload_json,version,created_at FROM work_versions WHERE work_id=? ORDER BY version DESC LIMIT 1`,
    [id]
  ).catch(()=>null);
  res.json({ ok:true, work: w, latest: v ? { version:v.version, created_at:v.created_at, payload: JSON.parse(v.payload_json||'{}') } : null });
});

app.post('/api/works', async (req, res) => {
  const user = await requireUser(req, res); if (!user) return;
  const title = String(req.body.title || 'Untitled').slice(0, 200);
  const kind = String(req.body.kind || 'song').slice(0, 32);
  const payload = req.body.payload || {};
  const id = uid('w_');
  const ts = now();
  await dbRun(`INSERT INTO works(id,owner_user_id,title,kind,is_deleted,created_at,updated_at)
    VALUES(?,?,?,?,0,?,?)`, [id, user.id, title, kind, ts, ts]
  );
  await dbRun(`INSERT INTO work_versions(id,work_id,version,payload_json,created_at)
    VALUES(?,?,?,?,?)`, [uid('wv_'), id, 1, JSON.stringify(payload), ts]
  );
  res.json({ ok:true, id });
});

app.post('/api/works/:id/save', async (req, res) => {
  const user = await requireUser(req, res); if (!user) return;
  const id = String(req.params.id);
  const payload = req.body.payload || {};
  const title = req.body.title ? String(req.body.title).slice(0,200) : null;
  const kind = req.body.kind ? String(req.body.kind).slice(0,32) : null;

  const w = await dbGet(`SELECT * FROM works WHERE id=? AND owner_user_id=?`, [id, user.id]).catch(()=>null);
  if (!w) return res.status(404).json({ ok:false, error:'not_found' });

  const last = await dbGet(`SELECT version FROM work_versions WHERE work_id=? ORDER BY version DESC LIMIT 1`, [id]).catch(()=>({version:0}));
  const nextV = Number(last?.version || 0) + 1;
  const ts = now();

  if (title || kind) {
    await dbRun(`UPDATE works SET title=COALESCE(?,title), kind=COALESCE(?,kind), updated_at=? WHERE id=?`,
      [title, kind, ts, id]
    );
  } else {
    await dbRun(`UPDATE works SET updated_at=? WHERE id=?`, [ts, id]);
  }

  await dbRun(`INSERT INTO work_versions(id,work_id,version,payload_json,created_at)
    VALUES(?,?,?,?,?)`, [uid('wv_'), id, nextV, JSON.stringify(payload), ts]
  );

  res.json({ ok:true, version: nextV });
});

app.post('/api/works/:id/delete', async (req, res) => {
  const user = await requireUser(req, res); if (!user) return;
  const id = String(req.params.id);
  const ts = now();
  const w = await dbGet(`SELECT * FROM works WHERE id=? AND owner_user_id=?`, [id, user.id]).catch(()=>null);
  if (!w) return res.status(404).json({ ok:false, error:'not_found' });
  await dbRun(`UPDATE works SET is_deleted=1, updated_at=? WHERE id=?`, [ts, id]);
  res.json({ ok:true });
});

app.post('/api/works/:id/restore', async (req, res) => {
  const user = await requireUser(req, res); if (!user) return;
  const id = String(req.params.id);
  const ts = now();
  const w = await dbGet(`SELECT * FROM works WHERE id=? AND owner_user_id=?`, [id, user.id]).catch(()=>null);
  if (!w) return res.status(404).json({ ok:false, error:'not_found' });
  await dbRun(`UPDATE works SET is_deleted=0, updated_at=? WHERE id=?`, [ts, id]);
  res.json({ ok:true });
});

// OAuth placeholders (keep routes so nginx proxy works)
// NOTE: real OAuth + Stripe webhook can be added without breaking /public routing.
app.get('/api/auth/google', (req,res)=>res.status(501).send('google oauth not enabled in this stable build'));
app.get('/api/auth/github', (req,res)=>res.status(501).send('github oauth not enabled in this stable build'));
app.get('/api/auth/facebook', (req,res)=>res.status(501).send('facebook oauth not enabled in this stable build'));
app.get('/oauth/wechat/callback', (req,res)=>res.status(501).send('wechat oauth not enabled in this stable build'));

app.listen(PORT, LISTEN_ADDR, () => {
  console.log(`[cssstudio] listening on http://${LISTEN_ADDR}:${PORT}`);
});
JS
}

write_public(){
  LOG "Writing public site files ..."
  safe_mkdir "$PUB"
  safe_mkdir "${PUB}/i18n"

  cat > "${PUB}/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1"/>
  <title>CSS Studio</title>
  <link rel="stylesheet" href="/public/styles.css"/>
</head>
<body>
  <div class="shell">
    <div class="hero">
      <div class="logoGlass">
        <div class="logoRing"></div>
        <div class="logoText">
          <div class="main">CSS</div>
          <div class="sub">STUDIO</div>
        </div>
      </div>
      <div class="tagline">Say “CSS”, witness the miracle.</div>
      <div class="ctaRow">
        <a class="btn" href="/app/">Enter</a>
      </div>
    </div>
  </div>
  <script>
    // keep root clean; app lives in /app/
  </script>
</body>
</html>
HTML

  cat > "${PUB}/app.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1"/>
  <title>CSS Studio / App</title>
  <link rel="stylesheet" href="/public/styles.css"/>
</head>
<body>
  <div id="app"></div>
  <script src="/public/app.js"></script>
</body>
</html>
HTML

  cat > "${PUB}/styles.css" <<'CSS'
:root{
  --green:#00ff3a;
  --bg:#050708;
  --glass: rgba(255,255,255,.06);
  --glass2: rgba(255,255,255,.12);
  --txt:#e9fff1;
  --muted:rgba(233,255,241,.65);
  --r:18px;
}
*{box-sizing:border-box}
html,body{height:100%}
body{
  margin:0;
  font-family: ui-sans-serif, system-ui, -apple-system, Segoe UI, Roboto, Arial;
  background: radial-gradient(1200px 800px at 50% 30%, rgba(0,255,58,.12), transparent 60%),
              radial-gradient(900px 600px at 20% 10%, rgba(0,255,58,.08), transparent 55%),
              var(--bg);
  color:var(--txt);
}
.shell{min-height:100%;display:flex;align-items:center;justify-content:center;padding:32px}
.hero{width:min(980px, 92vw);text-align:center}
.logoGlass{
  width:min(320px, 42vw);
  aspect-ratio:1/1;
  margin:0 auto 16px;
  border-radius:999px;
  background: linear-gradient(180deg, rgba(255,255,255,.10), rgba(255,255,255,.03));
  border:1px solid rgba(255,255,255,.14);
  backdrop-filter: blur(18px);
  -webkit-backdrop-filter: blur(18px);
  position:relative;
  overflow:hidden;
  box-shadow:
    0 0 0 1px rgba(0,255,58,.08) inset,
    0 24px 80px rgba(0,0,0,.55);
}
.logoRing{
  position:absolute;inset:10%;
  border-radius:999px;
  border:2px solid rgba(0,255,58,.22);
  box-shadow:
    0 0 18px rgba(0,255,58,.35),
    0 0 50px rgba(0,255,58,.18);
  animation: breathe 2.8s ease-in-out infinite;
}
@keyframes breathe{
  0%,100%{ transform:scale(0.98); filter:drop-shadow(0 0 18px rgba(0,255,58,.40)); opacity:.85;}
  50%{ transform:scale(1.06); filter:drop-shadow(0 0 34px rgba(0,255,58,.95)); opacity:1;}
}
.logoText{position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;letter-spacing:.18em}
.logoText .main{font-size:64px;font-weight:800}
.logoText .sub{font-size:18px;font-weight:700;color:var(--muted);margin-top:6px}
.tagline{color:var(--muted);margin:10px 0 22px}
.btn{
  display:inline-flex;align-items:center;justify-content:center;
  padding:12px 18px;border-radius:999px;
  background: rgba(0,255,58,.12);
  border:1px solid rgba(0,255,58,.28);
  color:var(--txt);text-decoration:none;
  box-shadow:0 10px 30px rgba(0,0,0,.45);
}
.btn:hover{background: rgba(0,255,58,.18)}

.appShell{min-height:100%;padding:18px}
.topbar{
  position:sticky;top:0;z-index:10;
  display:flex;gap:10px;align-items:center;justify-content:space-between;
  padding:10px 12px;margin:0 auto;
  width:min(1100px, 96vw);
  border-radius:16px;
  background:rgba(255,255,255,.05);
  border:1px solid rgba(255,255,255,.10);
  backdrop-filter: blur(14px);
}
.topbar .left{display:flex;align-items:center;gap:10px}
.pill{padding:8px 12px;border-radius:999px;background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.10);color:var(--muted);font-size:13px}
.mainGrid{
  width:min(1100px, 96vw);
  margin:14px auto;
  display:grid;
  grid-template-columns: 1fr;
  gap:14px;
}
.card{
  border-radius:var(--r);
  background:rgba(255,255,255,.05);
  border:1px solid rgba(255,255,255,.10);
  backdrop-filter: blur(14px);
  padding:14px;
}
.row{display:flex;gap:10px;flex-wrap:wrap}
.input{width:100%;padding:10px 12px;border-radius:12px;border:1px solid rgba(255,255,255,.14);background:rgba(0,0,0,.20);color:var(--txt)}
.small{font-size:12px;color:var(--muted)}
hr{border:none;border-top:1px solid rgba(255,255,255,.10);margin:12px 0}
@media (max-width:520px){
  .logoGlass{ width:min(260px, 72vw); } /* 手机端占宽约 1/3~1/2，后续可再调 */
  .logoText .main{font-size:56px}
}
CSS

  cat > "${PUB}/app.js" <<'JS'
(async function(){
  const $ = (sel)=>document.querySelector(sel);
  const el = (tag, cls)=>{ const n=document.createElement(tag); if(cls) n.className=cls; return n; };

  async function api(path, opts){
    const r = await fetch(path, Object.assign({ headers:{'Content-Type':'application/json'}}, opts||{}));
    const ct = r.headers.get('content-type')||'';
    const j = ct.includes('json') ? await r.json() : { ok:false, raw: await r.text() };
    if(!r.ok) throw Object.assign(new Error('HTTP '+r.status), {status:r.status, body:j});
    return j;
  }

  const root = $('#app');
  const shell = el('div','appShell');
  root.appendChild(shell);

  const top = el('div','topbar');
  const left = el('div','left');
  const right = el('div','row');
  top.append(left, right);
  shell.appendChild(top);

  const title = el('div','pill'); title.textContent='CSS Studio / App';
  const who = el('div','pill'); who.textContent='Loading...';
  left.append(title, who);

  const btnLogin = el('a','btn'); btnLogin.href='#'; btnLogin.textContent='Login (dummy)';
  const btnLogout = el('a','btn'); btnLogout.href='#'; btnLogout.textContent='Logout';
  right.append(btnLogin, btnLogout);

  const grid = el('div','mainGrid');
  shell.appendChild(grid);

  const cardMe = el('div','card');
  const cardWorks = el('div','card');
  const cardAnn = el('div','card');
  grid.append(cardAnn, cardMe, cardWorks);

  cardAnn.innerHTML = `<div style="font-weight:800">Announcement</div><div class="small" id="annText">Loading...</div>`;

  cardMe.innerHTML = `
    <div style="font-weight:800">Me</div>
    <div class="small">Admin features require matching email.</div>
    <hr/>
    <div class="row">
      <input id="email" class="input" placeholder="email for dummy login (e.g. ${'jingdudc@gmail.com'})"/>
      <a id="doLogin" class="btn" href="#">Login</a>
    </div>
    <div class="small" id="meJson"></div>
  `;

  cardWorks.innerHTML = `
    <div style="font-weight:800">Works (saved projects)</div>
    <div class="small">Soft delete + versions are enabled. This is the stable DB layer.</div>
    <hr/>
    <div class="row">
      <input id="wTitle" class="input" placeholder="title"/>
      <input id="wKind" class="input" placeholder="kind (song/opera/audio/video)" value="song"/>
      <a id="wCreate" class="btn" href="#">Create</a>
      <a id="wRefresh" class="btn" href="#">Refresh</a>
    </div>
    <div id="worksList" class="small" style="margin-top:10px"></div>
  `;

  async function refreshMe(){
    const me = await api('/api/me');
    who.textContent = me.loggedIn ? `Logged: ${me.user.email||me.user.name||me.user.id}` : 'Not logged in';
    $('#meJson').textContent = JSON.stringify(me, null, 2);
    return me;
  }

  async function refreshAnn(){
    const a = await api('/api/announcement');
    $('#annText').textContent = a.announcement ? a.announcement.message : '(none)';
  }

  async function refreshWorks(){
    const list = $('#worksList');
    list.textContent = 'Loading...';
    try{
      const r = await api('/api/works');
      const items = (r.works||[]);
      if(!items.length){ list.textContent='(no works yet)'; return; }
      list.innerHTML = '';
      items.forEach(w=>{
        const row = el('div');
        row.style.padding='8px 0';
        row.style.borderTop='1px solid rgba(255,255,255,.08)';
        row.innerHTML = `
          <div><b>${w.title}</b> <span class="small">(${w.kind}) ${w.is_deleted? ' [deleted]':''}</span></div>
          <div class="row" style="margin-top:6px">
            <a class="btn" href="#" data-act="open" data-id="${w.id}">Open</a>
            <a class="btn" href="#" data-act="delete" data-id="${w.id}">Soft Delete</a>
            <a class="btn" href="#" data-act="restore" data-id="${w.id}">Restore</a>
          </div>
        `;
        list.appendChild(row);
      });
    }catch(e){
      list.textContent = '(login required to view works)';
    }
  }

  btnLogin.onclick = async (e)=>{ e.preventDefault(); $('#email').focus(); };
  btnLogout.onclick = async (e)=>{ e.preventDefault(); await api('/api/logout'); await refreshMe(); await refreshWorks(); };

  $('#doLogin').onclick = async (e)=>{
    e.preventDefault();
    const email = ($('#email').value||'').trim();
    if(!email) return alert('enter email');
    await api('/api/login_dummy', { method:'POST', body: JSON.stringify({email}) });
    await refreshMe();
    await refreshWorks();
  };

  $('#wCreate').onclick = async (e)=>{
    e.preventDefault();
    const title = ($('#wTitle').value||'Untitled').trim();
    const kind = ($('#wKind').value||'song').trim();
    const payload = {
      meta: { title, kind, createdBy: 'ui' },
      lyric: { template: 'jingdian_10', sections: [] }
    };
    await api('/api/works', { method:'POST', body: JSON.stringify({ title, kind, payload }) });
    await refreshWorks();
  };

  $('#wRefresh').onclick = async (e)=>{ e.preventDefault(); await refreshWorks(); };

  $('#worksList').onclick = async (e)=>{
    const a = e.target.closest('a'); if(!a) return;
    e.preventDefault();
    const act = a.getAttribute('data-act');
    const id = a.getAttribute('data-id');
    if(!act || !id) return;
    if(act==='open'){
      const r = await api('/api/works/'+id);
      alert(JSON.stringify(r.latest?.payload||{}, null, 2));
    }
    if(act==='delete'){
      await api('/api/works/'+id+'/delete', {method:'POST', body: JSON.stringify({})});
      await refreshWorks();
    }
    if(act==='restore'){
      await api('/api/works/'+id+'/restore', {method:'POST', body: JSON.stringify({})});
      await refreshWorks();
    }
  };

  await refreshAnn();
  await refreshMe();
  await refreshWorks();
})();
JS

  # Minimal i18n seed (extend later)
  cat > "${PUB}/i18n/en.json" <<'JSON'
{ "appTitle":"CSS Studio", "enter":"Enter" }
JSON
  cat > "${PUB}/i18n/zh.json" <<'JSON'
{ "appTitle":"CSS Studio", "enter":"进入" }
JSON
}

write_systemd(){
  LOG "Writing systemd unit: ${SYSTEMD_UNIT} ..."
  sudo tee "$SYSTEMD_UNIT" >/dev/null <<UNIT
[Unit]
Description=CSS Studio (${DOMAIN})
After=network.target

[Service]
Type=simple
WorkingDirectory=${WEB}
ExecStart=/usr/bin/node ${WEB}/server.cjs
Restart=always
RestartSec=2
EnvironmentFile=${ENV_FILE}
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT

  # Drop-in: kill port before start (avoid EADDRINUSE)
  sudo mkdir -p /etc/systemd/system/cssstudio.service.d
  sudo tee /etc/systemd/system/cssstudio.service.d/10-clean-port.conf >/dev/null <<'UNIT'
[Service]
ExecStartPre=/bin/sh -lc 'pids="$(/usr/sbin/ss -lptn "sport = :3000" 2>/dev/null | sed -n "s/.*pid=\([0-9]\+\).*/\1/p" | sort -u)"; if [ -n "$pids" ]; then echo "[cssstudio] killing pids on :3000 => $pids"; kill -TERM $pids 2>/dev/null || true; sleep 1; kill -KILL $pids 2>/dev/null || true; fi'
UNIT

  sudo tee /etc/systemd/system/cssstudio.service.d/20-env-sanity.conf >/dev/null <<'UNIT'
[Service]
ExecStartPre=/bin/sh -lc 'echo "[cssstudio] env sanity:"; test -f /etc/cssstudio/cssstudio.env || (echo "[cssstudio] MISSING /etc/cssstudio/cssstudio.env" && exit 1); . /etc/cssstudio/cssstudio.env; echo "  PORT=${PORT:-3000}"; echo "  CSS_DOMAIN=${CSS_DOMAIN:-}"; echo "  CSS_SESSION_SECRET=${CSS_SESSION_SECRET:+set}"; true'
UNIT
}

write_nginx(){
  LOG "Configuring nginx (static /public + proxy /api,/oauth,/stripe) ..."
  need_cmd nginx || { ERR "nginx missing. Install nginx first."; exit 1; }

  sudo tee "$NG_AVAILABLE" >/dev/null <<NG
map \$http_upgrade \$connection_upgrade { default upgrade; '' close; }

server {
  listen 80;
  server_name ${DOMAIN} www.${DOMAIN};

  location ^~ /public/ {
    alias ${PUB}/;
    access_log off;
    expires 1h;
    add_header Cache-Control "public, max-age=3600";
    try_files \$uri =404;
  }

  location = /favicon.ico {
    alias ${PUB}/favicon.ico;
    access_log off;
    expires 7d;
    try_files \$uri =404;
  }

  location = / {
    root ${PUB};
    try_files /index.html =404;
  }

  location ^~ /app/ {
    root ${PUB};
    try_files /app.html =404;
  }

  location ^~ /api/ {
    proxy_pass http://${LISTEN_ADDR}:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
  }

  location ^~ /oauth/ {
    proxy_pass http://${LISTEN_ADDR}:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
  }

  location ^~ /stripe/ {
    proxy_pass http://${LISTEN_ADDR}:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
  }
}

# If you already have Let's Encrypt certs, you can keep a 443 server.
# This block is safe even if certs are missing (nginx -t will fail),
# so we only enable it if cert files exist.
NG

  # Add 443 block only when cert exists to avoid breaking nginx -t
  if [ -f "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" ] && [ -f "/etc/letsencrypt/live/${DOMAIN}/privkey.pem" ]; then
    sudo tee -a "$NG_AVAILABLE" >/dev/null <<NG

server {
  listen 443 ssl http2;
  server_name ${DOMAIN} www.${DOMAIN};

  ssl_certificate /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;

  location ^~ /public/ {
    alias ${PUB}/;
    access_log off;
    expires 1h;
    add_header Cache-Control "public, max-age=3600";
    try_files \$uri =404;
  }

  location = /favicon.ico {
    alias ${PUB}/favicon.ico;
    access_log off;
    expires 7d;
    try_files \$uri =404;
  }

  location = / {
    root ${PUB};
    try_files /index.html =404;
  }

  location ^~ /app/ {
    root ${PUB};
    try_files /app.html =404;
  }

  location ^~ /api/ {
    proxy_pass http://${LISTEN_ADDR}:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
  }

  location ^~ /oauth/ {
    proxy_pass http://${LISTEN_ADDR}:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
  }

  location ^~ /stripe/ {
    proxy_pass http://${LISTEN_ADDR}:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
  }
}
NG
  else
    LOG "No certs for ${DOMAIN} under /etc/letsencrypt/live/${DOMAIN}/ , skipping 443 block (http only)."
  fi

  # enable canonical config
  sudo ln -sf "$NG_AVAILABLE" "$NG_ENABLED"

  # disable other enabled sites that also claim this domain (avoid conflicts)
  for f in /etc/nginx/sites-enabled/*; do
    [ -e "$f" ] || continue
    bn="$(basename "$f")"
    [ "$bn" = "cssstudio.app" ] && continue
    if sudo grep -qE "server_name\s+.*${DOMAIN}|server_name\s+.*www\.${DOMAIN}" "$f" 2>/dev/null; then
      LOG "Disabling conflicting nginx site: $f"
      sudo mv "$f" "$f.bak.$(date +%s)" || true
    fi
  done

  sudo nginx -t
  sudo systemctl reload nginx
}

smoke_test(){
  LOG "Smoke test ..."
  curl -sS "http://${LISTEN_ADDR}:${PORT}/api/health" || true
  echo
  LOG "Try:"
  echo "  open https://${DOMAIN}/"
  echo "  open https://${DOMAIN}/app/"
  echo "  curl -I https://${DOMAIN}/public/styles.css | sed -n '1,15p'"
  echo "  cssstudio-status"
}

main(){
  stop_service

  LOG "Preparing directories ..."
  safe_mkdir "$ROOT"
  safe_mkdir "$WEB"
  safe_mkdir "$PUB"
  safe_mkdir "$DATA"

  write_helpers
  write_env

  # migration BEFORE writing server/public (DB restore only if missing)
  maybe_restore_migration

  write_package_json
  npm_install
  write_server
  write_public
  write_systemd
  write_nginx

  # permissions: make nginx readable
  sudo chown -R www-data:www-data "$ROOT" || true
  sudo chmod -R a+rX "$ROOT" || true

  start_service
  smoke_test

  LOG "DONE."
}

main "$@"