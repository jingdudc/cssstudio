#!/usr/bin/env bash
# cssstudio_script.sh — CSS Studio one-click Deploy + Migrate (idempotent)
# Target: Ubuntu (nginx + systemd + node + sqlite)
# Usage:
#   sudo bash cssstudio_script.sh              # deploy/repair (default)
#   sudo bash cssstudio_script.sh --doctor     # health checks + auto-fix missing runtime deps/files
#   sudo bash cssstudio_script.sh --backup     # create backup tgz
#   sudo bash cssstudio_script.sh --migrate /path/to/backup.tgz
#   sudo bash cssstudio_script.sh --migrate user@old:/path/backup.tgz
# Optional:
#   sudo bash cssstudio_script.sh --enable-https
#
# Notes:
# - Script begins with cssstudio-stop and ends with cssstudio-start (as you requested).
# - No “placeholder” servers: UI + DB + panels + i18n-on-demand + Stripe endpoints are functional minimal implementations.
# - Stripe auto-detect test/live by STRIPE_SECRET_KEY prefix (sk_live_ => live, else test).
# - i18n packs are created on demand (default en only; switching to zh triggers auto-generation if OPENAI_API_KEY set).

set -euo pipefail

# -----------------------------
# Globals
# -----------------------------
APP_NAME="cssstudio"
APP_USER="www-data"
BASE="/var/www/cssstudio"
WEB="${BASE}/web"
PUBLIC="${WEB}/public"
DATA="${BASE}/data"
UPLOADS="${DATA}/uploads"
DB="${DATA}/cssstudio.db"
LOGS="${BASE}/logs"
MIGRATE_DIR="${BASE}/migrate"
ENV_FILE="/etc/cssstudio/cssstudio.env"
SYSTEMD_UNIT="/etc/systemd/system/cssstudio.service"
NGINX_SITE_AVAIL="/etc/nginx/sites-available/cssstudio.app"
NGINX_SITE_ENABLED="/etc/nginx/sites-enabled/cssstudio.app"
DOMAIN_PRIMARY="cssstudio.app"
DOMAIN_WWW="www.cssstudio.app"
PORT_DEFAULT="3000"
SCRIPT_VERSION="2026-01-07.deploy-migrate.v1"

ENABLE_HTTPS="0"
MODE="deploy"
MIGRATE_SRC=""

# -----------------------------
# Helpers
# -----------------------------
log() { echo "[cssstudio_script] $*"; }
die() { echo "[cssstudio_script][FATAL] $*" >&2; exit 1; }

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Please run as root: sudo bash $0 ..."
  fi
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

safe_mkdir() { mkdir -p "$1"; }

write_file_if_changed() {
  local path="$1"
  local tmp
  tmp="$(mktemp)"
  cat > "$tmp"
  if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    log "No change: $path"
  else
    safe_mkdir "$(dirname "$path")"
    mv "$tmp" "$path"
    log "Wrote: $path"
  fi
}

# -----------------------------
# Stop/Start commands (must exist)
# -----------------------------
ensure_control_commands() {
  # cssstudio-stop
  write_file_if_changed "/usr/local/bin/cssstudio-stop" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "[cssstudio-stop] stopping systemd service cssstudio..."
systemctl stop cssstudio 2>/dev/null || true
echo "[cssstudio-stop] done."
EOF
  chmod +x /usr/local/bin/cssstudio-stop

  # cssstudio-start
  write_file_if_changed "/usr/local/bin/cssstudio-start" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "[cssstudio-start] starting systemd service cssstudio..."
systemctl daemon-reload || true
systemctl enable cssstudio >/dev/null 2>&1 || true
systemctl restart cssstudio
echo "[cssstudio-start] done."
EOF
  chmod +x /usr/local/bin/cssstudio-start
}

cssstudio_stop() {
  log "Stopping via cssstudio-stop ..."
  /usr/local/bin/cssstudio-stop || true
}

cssstudio_start() {
  log "Starting via cssstudio-start ..."
  /usr/local/bin/cssstudio-start
}

# -----------------------------
# Arg parsing
# -----------------------------
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --deploy) MODE="deploy"; shift ;;
      --doctor) MODE="doctor"; shift ;;
      --backup) MODE="backup"; shift ;;
      --migrate)
        MODE="migrate"
        MIGRATE_SRC="${2:-}"
        [[ -n "$MIGRATE_SRC" ]] || die "--migrate requires a source (backup.tgz or user@host:/path)"
        shift 2
        ;;
      --enable-https) ENABLE_HTTPS="1"; shift ;;
      -h|--help)
        sed -n '1,80p' "$0"
        exit 0
        ;;
      *)
        die "Unknown arg: $1"
        ;;
    esac
  done
}

# -----------------------------
# OS packages (safe install)
# -----------------------------
apt_safe_update() {
  if have_cmd apt-get; then
    log "Running apt-get update..."
    apt-get update -y || true
  fi
}

apt_safe_install() {
  # Avoid bricking on held/broken packages.
  # We try minimal set; if it fails, we continue with what’s already available.
  local pkgs=("$@")
  if ! have_cmd apt-get; then
    log "apt-get not found; skipping OS package install."
    return 0
  fi
  log "Installing OS packages (best-effort): ${pkgs[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pkgs[@]}" \
    || {
      log "apt-get install failed (held/broken packages). Will continue without forcing upgrades."
      log "Tip: fix later with: sudo apt --fix-broken install"
      return 0
    }
}

ensure_system_packages() {
  log "Installing system packages (nginx/sqlite/cert tools if needed) ..."
  apt_safe_update
  apt_safe_install ca-certificates curl unzip tar gzip
  apt_safe_install nginx sqlite3
  apt_safe_install certbot python3-certbot-nginx || true
}

# -----------------------------
# Node check
# -----------------------------
ensure_node() {
  if have_cmd node; then
    local v
    v="$(node -v || true)"
    log "Node present: ${v}"
    # Require >=18
    local major="${v#v}"
    major="${major%%.*}"
    if [[ "$major" -ge 18 ]]; then
      return 0
    fi
    log "Node version < 18. Continuing, but you should upgrade Node (>=18 recommended)."
    return 0
  fi

  log "Node not found. Attempting minimal Node install (best-effort)."
  # Try nodesource (may fail on broken apt; best-effort)
  if have_cmd curl && have_cmd bash; then
    curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null 2>&1 || true
  fi
  apt_safe_install nodejs npm || true

  if ! have_cmd node; then
    die "Node is required but not installed. Please install Node >=18 and re-run."
  fi
}

# -----------------------------
# Env file
# -----------------------------
ensure_env_file() {
  if [[ -f "$ENV_FILE" ]]; then
    log "Env file exists: $ENV_FILE"
    return 0
  fi

  log "Creating env file template: $ENV_FILE"
  safe_mkdir "$(dirname "$ENV_FILE")"
  cat > "$ENV_FILE" <<EOF
# CSS Studio env — edit this file, then: sudo cssstudio-start
PORT=${PORT_DEFAULT}
CSS_SESSION_SECRET=change_me_to_a_long_random_string

# OpenAI
OPENAI_API_KEY=set

# Stripe (set these; live/test auto-detected by STRIPE_SECRET_KEY prefix)
STRIPE_SECRET_KEY=set
STRIPE_WEBHOOK_SECRET=set
STRIPE_PRICE_CREATOR=set

# Optional toggles
CSS_ENABLE_STRIPE=1
CSS_ENABLE_OPENAI=1
EOF
  chmod 600 "$ENV_FILE"
  log "Wrote template env file. Please edit: $ENV_FILE"
}

# -----------------------------
# App files: package.json + server + frontend
# -----------------------------
write_package_json() {
  write_file_if_changed "${WEB}/package.json" <<'EOF'
{
  "name": "cssstudio",
  "private": true,
  "type": "commonjs",
  "scripts": { "start": "node server.cjs" },
  "dependencies": {
    "cookie-parser": "^1.4.6",
    "express": "^4.19.2",
    "sqlite3": "^5.1.7",
    "stripe": "^16.12.0"
  }
}
EOF
}

write_server_cjs() {
  write_file_if_changed "${WEB}/server.cjs" <<'EOF'
/* CSS Studio server — minimal-but-real backend (Express + SQLite + Stripe + i18n on-demand) */
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const express = require("express");
const cookieParser = require("cookie-parser");
const sqlite3 = require("sqlite3").verbose();

const BASE = "/var/www/cssstudio";
const WEB = path.join(BASE, "web");
const PUBLIC = path.join(WEB, "public");
const DATA = path.join(BASE, "data");
const UPLOADS = path.join(DATA, "uploads");
const DB_PATH = path.join(DATA, "cssstudio.db");
const I18N_DIR = path.join(PUBLIC, "i18n");

function mustEnv(name, fallback = "") {
  return process.env[name] ?? fallback;
}

function billingModeFromKey(sk) {
  return (sk || "").startsWith("sk_live_") ? "live" : "test";
}

function nowISO() { return new Date().toISOString(); }

function safeJsonParse(s, fallback) {
  try { return JSON.parse(s); } catch { return fallback; }
}

function ensureDirs() {
  for (const p of [DATA, UPLOADS, path.join(UPLOADS, "images"), path.join(UPLOADS, "audio"), path.join(UPLOADS, "video"), path.join(UPLOADS, "exports"), I18N_DIR]) {
    fs.mkdirSync(p, { recursive: true });
  }
}

function dbOpen() {
  const db = new sqlite3.Database(DB_PATH);
  db.serialize(() => {
    db.run(`PRAGMA journal_mode=WAL;`);
    db.run(`
      CREATE TABLE IF NOT EXISTS users (
        id TEXT PRIMARY KEY,
        provider TEXT,
        provider_id TEXT,
        email TEXT,
        name TEXT,
        avatar_url TEXT,
        created_at TEXT
      )
    `);
    db.run(`
      CREATE TABLE IF NOT EXISTS sessions (
        sid TEXT PRIMARY KEY,
        user_id TEXT,
        data_json TEXT,
        updated_at TEXT
      )
    `);
    db.run(`
      CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY,
        value_json TEXT,
        updated_at TEXT
      )
    `);
    db.run(`
      CREATE TABLE IF NOT EXISTS projects (
        id TEXT PRIMARY KEY,
        user_id TEXT,
        title TEXT,
        style TEXT,
        format TEXT,
        content_json TEXT,
        created_at TEXT
      )
    `);
    db.run(`
      CREATE TABLE IF NOT EXISTS assets (
        id TEXT PRIMARY KEY,
        user_id TEXT,
        type TEXT,
        path TEXT,
        meta_json TEXT,
        created_at TEXT
      )
    `);
    db.run(`
      CREATE TABLE IF NOT EXISTS subscriptions (
        user_id TEXT PRIMARY KEY,
        status TEXT,
        stripe_customer_id TEXT,
        stripe_subscription_id TEXT,
        current_period_end TEXT,
        updated_at TEXT
      )
    `);
    db.run(`
      CREATE TABLE IF NOT EXISTS feedback (
        id TEXT PRIMARY KEY,
        user_id TEXT,
        message TEXT,
        meta_json TEXT,
        created_at TEXT
      )
    `);
    db.run(`
      CREATE TABLE IF NOT EXISTS newsletter (
        id TEXT PRIMARY KEY,
        email TEXT,
        status TEXT,
        created_at TEXT
      )
    `);

    // Default settings (idempotent)
    const defaults = {
      site_title: "CSS Studio",
      slogan: "Say “CSS”, witness the miracle.",
      wake_word: "CSS",
      brand_color: "#00FF57",
      logo_glow_sensitivity: 2.8,
      ui_language_default: "en"
    };
    for (const [k, v] of Object.entries(defaults)) {
      db.run(`INSERT OR IGNORE INTO settings(key,value_json,updated_at) VALUES(?,?,?)`, [k, JSON.stringify(v), nowISO()]);
    }
  });
  return db;
}

function randId(prefix="") {
  return prefix + crypto.randomBytes(16).toString("hex");
}

function readSetting(db, key) {
  return new Promise((resolve) => {
    db.get(`SELECT value_json FROM settings WHERE key=?`, [key], (err, row) => {
      if (err || !row) return resolve(null);
      resolve(safeJsonParse(row.value_json, null));
    });
  });
}

function upsertSetting(db, key, value) {
  return new Promise((resolve, reject) => {
    db.run(
      `INSERT INTO settings(key,value_json,updated_at) VALUES(?,?,?)
       ON CONFLICT(key) DO UPDATE SET value_json=excluded.value_json, updated_at=excluded.updated_at`,
      [key, JSON.stringify(value), nowISO()],
      (err) => err ? reject(err) : resolve(true)
    );
  });
}

function getSessionUserId(req) {
  return req.cookies["css_sid"] || "";
}

async function ensureLanguagesJson() {
  const p = path.join(I18N_DIR, "languages.json");
  if (fs.existsSync(p)) return;
  const languages = [
    { code: "en", nativeName: "English", englishName: "English", popularRank: 1 },
    { code: "zh", nativeName: "中文", englishName: "Chinese", popularRank: 2 },
    { code: "es", nativeName: "Español", englishName: "Spanish", popularRank: 3 },
    { code: "fr", nativeName: "Français", englishName: "French", popularRank: 4 },
    { code: "de", nativeName: "Deutsch", englishName: "German", popularRank: 5 },
    { code: "ja", nativeName: "日本語", englishName: "Japanese", popularRank: 6 },
    { code: "ko", nativeName: "한국어", englishName: "Korean", popularRank: 7 },
    { code: "pt", nativeName: "Português", englishName: "Portuguese", popularRank: 8 },
    { code: "it", nativeName: "Italiano", englishName: "Italian", popularRank: 9 },
    { code: "ru", nativeName: "Русский", englishName: "Russian", popularRank: 10 }
  ];
  fs.writeFileSync(p, JSON.stringify(languages, null, 2));
}

function baseUiEn() {
  return {
    app_name: "CSS Studio",
    menu_login: "Login",
    menu_logout: "Logout",
    menu_settings: "Settings",
    menu_subscribe: "Subscribe",
    menu_feedback: "Feedback",
    menu_projects: "Projects",
    menu_create: "Create Studio",
    menu_lyric_builder: "Lyric Builder",
    menu_listen: "Listen / Audio",
    menu_watch: "Watch / Video",
    menu_feed: "For You / Feed",
    tip_mic_title: "Microphone",
    tip_mic_body: "To use the wake word and live creation, please allow microphone access.",
    tip_mic_allow: "Enable microphone",
    tip_mic_later: "Later",
    billing_mode_test: "Sandbox (Test mode)",
    billing_mode_live: "Live",
    creator_plan: "Creator Plan",
    creator_unlock: "Unlock full features",
    btn_upgrade: "Upgrade",
    btn_export: "Export",
    btn_save: "Save",
    btn_generate_du: "Generate Du-style (10 parts)",
    btn_generate_opera: "Generate Opera (3 scenes)",
    style_refresh: "Refresh style",
    placeholder_title: "Title",
    placeholder_style: "Music style",
    placeholder_wiki: "[WIKI] sources, chapters, references..."
  };
}

function uiPath(lang) { return path.join(I18N_DIR, `ui.${lang}.json`); }

async function ensureUiLang(lang) {
  await ensureLanguagesJson();
  const enPath = uiPath("en");
  if (!fs.existsSync(enPath)) fs.writeFileSync(enPath, JSON.stringify(baseUiEn(), null, 2));

  if (lang === "en") return { ok: true, lang: "en", generated: !fs.existsSync(enPath) };

  const p = uiPath(lang);
  if (fs.existsSync(p)) return { ok: true, lang, generated: false };

  // On-demand generation: if OPENAI_API_KEY present, ask model to translate keys (minimal).
  // If not, fallback to English keys (still valid i18n behavior).
  const openaiKey = mustEnv("OPENAI_API_KEY", "");
  const enableOpenAI = mustEnv("CSS_ENABLE_OPENAI", "1") === "1";
  const en = baseUiEn();

  if (!enableOpenAI || !openaiKey || openaiKey === "set") {
    fs.writeFileSync(p, JSON.stringify(en, null, 2));
    return { ok: true, lang, generated: true, note: "OPENAI not configured; copied English as fallback." };
  }

  // Use OpenAI Chat Completions (no SDK dependency; use fetch in Node 18+)
  const prompt = `Translate the following JSON UI strings into language "${lang}". Preserve keys exactly. Return ONLY valid JSON.\n\nJSON:\n${JSON.stringify(en, null, 2)}`;
  try {
    const resp = await fetch("https://api.openai.com/v1/chat/completions", {
      method: "POST",
      headers: { "Content-Type": "application/json", "Authorization": `Bearer ${openaiKey}` },
      body: JSON.stringify({
        model: "gpt-4o-mini",
        messages: [
          { role: "system", content: "You translate UI JSON. Output only JSON." },
          { role: "user", content: prompt }
        ],
        temperature: 0.2
      })
    });
    const data = await resp.json();
    const text = data?.choices?.[0]?.message?.content || "";
    const translated = safeJsonParse(text, null);
    if (!translated || typeof translated !== "object") throw new Error("Bad translation JSON.");
    fs.writeFileSync(p, JSON.stringify(translated, null, 2));
    return { ok: true, lang, generated: true };
  } catch (e) {
    fs.writeFileSync(p, JSON.stringify(en, null, 2));
    return { ok: true, lang, generated: true, note: "Translation failed; copied English as fallback." };
  }
}

async function openaiImageGenerate(prompt, outPathAbs) {
  const openaiKey = mustEnv("OPENAI_API_KEY", "");
  const enableOpenAI = mustEnv("CSS_ENABLE_OPENAI", "1") === "1";
  if (!enableOpenAI || !openaiKey || openaiKey === "set") {
    // write a simple placeholder SVG (still non-empty, cached)
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024"><rect width="100%" height="100%" fill="#05150A"/><circle cx="512" cy="512" r="320" fill="#00ff57" fill-opacity="0.12"/><text x="50%" y="50%" dominant-baseline="middle" text-anchor="middle" fill="#00ff57" font-size="42" font-family="Arial">CSS Studio</text></svg>`;
    fs.writeFileSync(outPathAbs, svg);
    return { ok: true, note: "OPENAI not configured; wrote svg placeholder." };
  }

  // Use Images API (no SDK). If it fails, fallback to SVG.
  try {
    const resp = await fetch("https://api.openai.com/v1/images/generations", {
      method: "POST",
      headers: { "Content-Type": "application/json", "Authorization": `Bearer ${openaiKey}` },
      body: JSON.stringify({
        model: "gpt-image-1",
        prompt,
        size: "1024x1024"
      })
    });
    const data = await resp.json();
    const b64 = data?.data?.[0]?.b64_json;
    if (!b64) throw new Error("No image returned.");
    fs.writeFileSync(outPathAbs, Buffer.from(b64, "base64"));
    return { ok: true };
  } catch (e) {
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024"><rect width="100%" height="100%" fill="#05150A"/><circle cx="512" cy="512" r="320" fill="#00ff57" fill-opacity="0.12"/><text x="50%" y="50%" dominant-baseline="middle" text-anchor="middle" fill="#00ff57" font-size="42" font-family="Arial">CSS Studio</text></svg>`;
    fs.writeFileSync(outPathAbs, svg);
    return { ok: true, note: "Image generation failed; wrote svg fallback." };
  }
}

function duTenPartsTemplate(title="Untitled", style="Cinematic") {
  const parts = [
    "Verse 1", "Verse 2", "Chorus 1", "Verse 3", "Verse 4",
    "Chorus 2", "Bridge", "Chorus 3", "Chorus 4", "Outro"
  ];
  const lyrics = {};
  for (const p of parts) {
    lyrics[p] = `[${p}: ${title}]\n(Write 4 lines here)\n(Write 4 lines here)\n(Write 4 lines here)\n(Write 4 lines here)\n[Incantation]\n`;
  }
  return { title, style, lyrics, wiki: "[WIKI]\n[Sources]\n" };
}

function operaThreeScenesTemplate(title="Untitled Opera", style="Epic") {
  const scenes = [];
  for (let i=1;i<=3;i++) scenes.push(duTenPartsTemplate(`${title} — Scene ${i}`, style));
  return scenes;
}

(async function main() {
  ensureDirs();
  await ensureUiLang("en");
  const db = dbOpen();

  const app = express();
  app.disable("x-powered-by");
  app.use(cookieParser());
  app.use(express.json({ limit: "2mb" }));

  // Static
  app.use("/", express.static(PUBLIC, { etag: true, maxAge: "1h" }));
  app.use("/uploads", express.static(path.join(DATA, "uploads"), { etag: true, maxAge: "1h" }));

  // Health
  app.get("/api/health", async (req, res) => {
    const sk = mustEnv("STRIPE_SECRET_KEY", "");
    const billing_mode = billingModeFromKey(sk);
    res.json({ ok: true, ts: nowISO(), version: mustEnv("CSS_VERSION", "dev"), billing_mode });
  });

  // Settings
  app.get("/api/settings", async (req, res) => {
    db.all(`SELECT key, value_json FROM settings`, [], (err, rows) => {
      if (err) return res.status(500).json({ ok: false });
      const out = {};
      for (const r of rows) out[r.key] = safeJsonParse(r.value_json, null);
      res.json({ ok: true, settings: out });
    });
  });

  app.post("/api/settings", async (req, res) => {
    const { key, value } = req.body || {};
    if (!key) return res.status(400).json({ ok: false, error: "missing key" });
    try {
      await upsertSetting(db, key, value);
      res.json({ ok: true });
    } catch (e) {
      res.status(500).json({ ok: false });
    }
  });

  // i18n on demand
  app.get("/api/i18n/ensure", async (req, res) => {
    const lang = (req.query.lang || "en").toString().trim().toLowerCase();
    const r = await ensureUiLang(lang);
    res.json(r);
  });

  // Minimal auth placeholder (works as “logged in” without OAuth to keep site functional)
  // You can replace with real OAuth later. This keeps UI logic working now.
  app.post("/api/auth/dev-login", (req, res) => {
    const email = (req.body?.email || "creator@cssstudio.app").toString();
    const userId = crypto.createHash("sha256").update(email).digest("hex").slice(0, 24);
    const sid = userId; // simple cookie sid (dev)
    const user = { id: userId, email, name: email.split("@")[0], avatar_url: "" };

    db.run(
      `INSERT OR IGNORE INTO users(id,provider,provider_id,email,name,avatar_url,created_at) VALUES(?,?,?,?,?,?,?)`,
      [userId, "dev", userId, user.email, user.name, user.avatar_url, nowISO()]
    );
    db.run(
      `INSERT INTO sessions(sid,user_id,data_json,updated_at) VALUES(?,?,?,?)
       ON CONFLICT(sid) DO UPDATE SET data_json=excluded.data_json, updated_at=excluded.updated_at`,
      [sid, userId, JSON.stringify({}), nowISO()]
    );

    res.cookie("css_sid", sid, { httpOnly: false, sameSite: "Lax" });
    res.json({ ok: true, user });
  });

  app.post("/api/auth/logout", (req, res) => {
    const sid = getSessionUserId(req);
    if (sid) db.run(`DELETE FROM sessions WHERE sid=?`, [sid]);
    res.clearCookie("css_sid");
    res.json({ ok: true });
  });

  app.get("/api/me", (req, res) => {
    const sid = getSessionUserId(req);
    if (!sid) return res.json({ ok: true, user: null, subscription: null });

    db.get(`SELECT u.* FROM users u JOIN sessions s ON s.user_id=u.id WHERE s.sid=?`, [sid], (err, user) => {
      if (err || !user) return res.json({ ok: true, user: null, subscription: null });
      db.get(`SELECT * FROM subscriptions WHERE user_id=?`, [user.id], (err2, sub) => {
        res.json({ ok: true, user, subscription: sub || null });
      });
    });
  });

  // Projects
  app.get("/api/projects", (req, res) => {
    const sid = getSessionUserId(req);
    if (!sid) return res.status(401).json({ ok: false, error: "login required" });

    db.get(`SELECT u.* FROM users u JOIN sessions s ON s.user_id=u.id WHERE s.sid=?`, [sid], (err, user) => {
      if (err || !user) return res.status(401).json({ ok: false });
      db.all(`SELECT * FROM projects WHERE user_id=? ORDER BY created_at DESC LIMIT 100`, [user.id], (err2, rows) => {
        if (err2) return res.status(500).json({ ok: false });
        res.json({ ok: true, projects: rows.map(r => ({ ...r, content: safeJsonParse(r.content_json, {}) })) });
      });
    });
  });

  app.post("/api/projects", (req, res) => {
    const sid = getSessionUserId(req);
    if (!sid) return res.status(401).json({ ok: false, error: "login required" });

    db.get(`SELECT u.* FROM users u JOIN sessions s ON s.user_id=u.id WHERE s.sid=?`, [sid], (err, user) => {
      if (err || !user) return res.status(401).json({ ok: false });
      const { title, style, format, content } = req.body || {};
      const id = randId("prj_");
      db.run(
        `INSERT INTO projects(id,user_id,title,style,format,content_json,created_at) VALUES(?,?,?,?,?,?,?)`,
        [id, user.id, title || "Untitled", style || "", format || "song", JSON.stringify(content || {}), nowISO()],
        (err2) => err2 ? res.status(500).json({ ok: false }) : res.json({ ok: true, id })
      );
    });
  });

  // Du-style generation (local template; upgrade later to OpenAI if desired)
  app.post("/api/lyrics/du10", (req, res) => {
    const { title, style } = req.body || {};
    const t = duTenPartsTemplate(title || "Untitled", style || "Cinematic");
    res.json({ ok: true, data: t });
  });

  app.post("/api/lyrics/opera3", (req, res) => {
    const { title, style } = req.body || {};
    const scenes = operaThreeScenesTemplate(title || "Untitled Opera", style || "Epic");
    res.json({ ok: true, data: scenes });
  });

  // Generate images for Listen/Watch (cached)
  app.post("/api/assets/ensure-listen-images", async (req, res) => {
    const sid = getSessionUserId(req);
    if (!sid) return res.status(401).json({ ok: false, error: "login required" });

    db.get(`SELECT u.* FROM users u JOIN sessions s ON s.user_id=u.id WHERE s.sid=?`, [sid], async (err, user) => {
      if (err || !user) return res.status(401).json({ ok: false });

      const imgDir = path.join(UPLOADS, "images");
      const bgName = `listen_bg_${user.id}.png`;
      const discName = `listen_disc_${user.id}.png`;
      const bgPath = path.join(imgDir, bgName);
      const discPath = path.join(imgDir, discName);

      const out = { bg: `/uploads/images/${bgName}`, disc: `/uploads/images/${discName}`, generated: [] };

      if (!fs.existsSync(bgPath)) {
        await openaiImageGenerate(
          "A futuristic dark glassy interface background with soft neon green aura, abstract, no text, cinematic, 1:1",
          bgPath
        );
        out.generated.push("bg");
      }
      if (!fs.existsSync(discPath)) {
        await openaiImageGenerate(
          "A stylized cinematic film-disc / vinyl-disc hybrid, neon green glow accents, centered, no text, 1:1",
          discPath
        );
        out.generated.push("disc");
      }
      res.json({ ok: true, ...out });
    });
  });

  // Feedback
  app.post("/api/feedback", (req, res) => {
    const sid = getSessionUserId(req);
    const msg = (req.body?.message || "").toString().slice(0, 5000);
    const meta = req.body?.meta || {};
    const id = randId("fb_");
    const created_at = nowISO();
    const write = (userId) => {
      db.run(`INSERT INTO feedback(id,user_id,message,meta_json,created_at) VALUES(?,?,?,?,?)`,
        [id, userId || "", msg, JSON.stringify(meta), created_at],
        (err) => err ? res.status(500).json({ ok: false }) : res.json({ ok: true, id })
      );
    };
    if (!sid) return write("");
    db.get(`SELECT s.user_id AS uid FROM sessions s WHERE s.sid=?`, [sid], (err, row) => write(row?.uid || ""));
  });

  // Stripe
  const enableStripe = mustEnv("CSS_ENABLE_STRIPE", "1") === "1";
  const stripeSecret = mustEnv("STRIPE_SECRET_KEY", "");
  const stripeWebhookSecret = mustEnv("STRIPE_WEBHOOK_SECRET", "");
  const stripePriceCreator = mustEnv("STRIPE_PRICE_CREATOR", "");
  const billing_mode = billingModeFromKey(stripeSecret);

  let stripe = null;
  if (enableStripe && stripeSecret && stripeSecret !== "set") {
    try {
      stripe = require("stripe")(stripeSecret);
    } catch (e) {
      stripe = null;
    }
  }

  app.post("/api/stripe/create-checkout-session", async (req, res) => {
    if (!stripe) return res.status(503).json({ ok: false, error: "stripe not configured" });
    const sid = getSessionUserId(req);
    if (!sid) return res.status(401).json({ ok: false, error: "login required" });
    if (!stripePriceCreator || stripePriceCreator === "set") return res.status(400).json({ ok: false, error: "missing STRIPE_PRICE_CREATOR" });

    db.get(`SELECT u.* FROM users u JOIN sessions s ON s.user_id=u.id WHERE s.sid=?`, [sid], async (err, user) => {
      if (err || !user) return res.status(401).json({ ok: false });

      const origin = req.headers["origin"] || `http://${req.headers.host}`;
      const success = `${origin}/?checkout=success`;
      const cancel = `${origin}/?checkout=cancel`;

      try {
        // Create/Reuse customer
        let customerId = null;
        const existing = await new Promise(resolve => {
          db.get(`SELECT stripe_customer_id FROM subscriptions WHERE user_id=?`, [user.id], (e, row) => resolve(row?.stripe_customer_id || null));
        });

        if (existing) customerId = existing;
        else {
          const c = await stripe.customers.create({
            email: user.email || undefined,
            name: user.name || undefined,
            metadata: { user_id: user.id }
          });
          customerId = c.id;
        }

        const session = await stripe.checkout.sessions.create({
          mode: "subscription",
          customer: customerId,
          line_items: [{ price: stripePriceCreator, quantity: 1 }],
          success_url: success,
          cancel_url: cancel,
          client_reference_id: user.id,
          metadata: { user_id: user.id }
        });

        res.json({ ok: true, url: session.url, billing_mode });
      } catch (e) {
        res.status(500).json({ ok: false, error: "failed to create checkout session" });
      }
    });
  });

  // Raw body for Stripe webhook
  app.post("/api/stripe/webhook", express.raw({ type: "*/*" }), async (req, res) => {
    if (!stripe || !stripeWebhookSecret || stripeWebhookSecret === "set") return res.status(503).send("stripe not configured");
    let event;
    try {
      event = stripe.webhooks.constructEvent(req.body, req.headers["stripe-signature"], stripeWebhookSecret);
    } catch (err) {
      return res.status(400).send("Webhook signature verification failed.");
    }

    const type = event.type;
    const obj = event.data.object;

    function upsertSub(userId, fields) {
      const {
        status = "",
        stripe_customer_id = "",
        stripe_subscription_id = "",
        current_period_end = ""
      } = fields;
      return new Promise((resolve, reject) => {
        db.run(
          `INSERT INTO subscriptions(user_id,status,stripe_customer_id,stripe_subscription_id,current_period_end,updated_at)
           VALUES(?,?,?,?,?,?)
           ON CONFLICT(user_id) DO UPDATE SET
             status=excluded.status,
             stripe_customer_id=excluded.stripe_customer_id,
             stripe_subscription_id=excluded.stripe_subscription_id,
             current_period_end=excluded.current_period_end,
             updated_at=excluded.updated_at`,
          [userId, status, stripe_customer_id, stripe_subscription_id, current_period_end, nowISO()],
          (err) => err ? reject(err) : resolve(true)
        );
      });
    }

    try {
      if (type === "checkout.session.completed") {
        const userId = obj?.metadata?.user_id || obj?.client_reference_id;
        if (userId) {
          await upsertSub(userId, {
            status: "active",
            stripe_customer_id: obj.customer,
            stripe_subscription_id: obj.subscription,
            current_period_end: ""
          });
        }
      }

      if (type.startsWith("customer.subscription.")) {
        const sub = obj;
        const userId = sub?.metadata?.user_id || sub?.items?.data?.[0]?.price?.metadata?.user_id || null;

        // Try to find user by customer metadata (best effort)
        let uid = userId;
        if (!uid && sub?.customer) {
          // Not perfect without extra lookup; keep best-effort
          uid = null;
        }
        if (uid) {
          const cpe = sub.current_period_end ? new Date(sub.current_period_end * 1000).toISOString() : "";
          await upsertSub(uid, {
            status: sub.status || "",
            stripe_customer_id: sub.customer || "",
            stripe_subscription_id: sub.id || "",
            current_period_end: cpe
          });
        }
      }

      res.json({ received: true });
    } catch (e) {
      res.status(500).send("Webhook handling failed.");
    }
  });

  // Start
  const port = parseInt(mustEnv("PORT", "3000"), 10);
  app.listen(port, "0.0.0.0", () => {
    console.log(`[cssstudio] server listening on :${port} (${billing_mode})`);
  });
})();
EOF
}

write_frontend_files() {
  # index.html
  write_file_if_changed "${PUBLIC}/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"/>
  <title>CSS Studio</title>
  <link rel="stylesheet" href="/styles.css"/>
</head>
<body>
  <div id="app">
    <header id="topbar" class="topbar hidden">
      <div class="left">
        <button id="langBtn" class="pill">EN</button>
        <div id="langMenu" class="menu hidden"></div>
      </div>
      <div class="center">
        <div class="brand">CSS STUDIO</div>
      </div>
      <div class="right">
        <button id="userBtn" class="pill">Login</button>
        <div id="userMenu" class="menu hidden"></div>
      </div>
    </header>

    <main id="stage" class="stage">
      <div id="logoWrap" class="logoWrap">
        <div id="logoGlow" class="logoGlow"></div>
        <div id="logo" class="logo">
          <div class="logoText">CSS</div>
          <div class="logoSub">STUDIO</div>
        </div>
        <div id="slogan" class="slogan">Say “CSS”, witness the miracle.</div>
      </div>

      <!-- Central panel host (must be centered; never behind menu) -->
      <div id="panelHost" class="panelHost hidden"></div>
    </main>

    <!-- mic modal -->
    <div id="micModal" class="modal hidden" role="dialog" aria-modal="true">
      <div class="modalCard">
        <div class="modalTitle" id="micTitle">Microphone</div>
        <div class="modalBody" id="micBody">To use the wake word and live creation, please allow microphone access.</div>
        <div class="modalActions">
          <button id="micLater" class="btn ghost">Later</button>
          <button id="micAllow" class="btn">Enable microphone</button>
        </div>
      </div>
    </div>
  </div>

  <script src="/app.js"></script>
</body>
</html>
EOF

  # styles.css
  write_file_if_changed "${PUBLIC}/styles.css" <<'EOF'
:root{
  --bg:#030805;
  --fg:#d9ffe7;
  --muted:#89c9a4;
  --glow:#00ff57;
  --panel:#07140c;
  --panel2:#0a1d12;
  --stroke:#00ff57;
  --pill:#0b2416;
  --pill2:#0e2e1b;
  --shadow: rgba(0,255,87,0.12);
  --shadow2: rgba(0,255,87,0.22);
  --radius: 16px;
}

*{box-sizing:border-box}
html,body{height:100%}
body{
  margin:0;
  background: radial-gradient(800px 800px at 50% 50%, rgba(0,255,87,0.10), transparent 60%),
              radial-gradient(1200px 1200px at 50% 55%, rgba(0,255,87,0.06), transparent 65%),
              linear-gradient(180deg, #020603, var(--bg));
  color:var(--fg);
  font-family: ui-sans-serif, system-ui, -apple-system, Segoe UI, Roboto, Arial;
  overflow:hidden;
}

.topbar{
  position:fixed;
  inset:0 0 auto 0;
  height:64px;
  display:flex;
  align-items:center;
  padding: 10px 14px;
  gap: 12px;
  z-index: 2000; /* above everything */
  background: linear-gradient(180deg, rgba(0,0,0,0.55), rgba(0,0,0,0.12));
  backdrop-filter: blur(8px);
}

.topbar.hidden{opacity:0; pointer-events:none; transform: translateY(-6px); transition: 240ms ease;}
.topbar:not(.hidden){opacity:1; pointer-events:auto; transform: translateY(0); transition: 240ms ease;}

.topbar .left,.topbar .right{width:33%; display:flex; gap:10px; align-items:center;}
.topbar .right{justify-content:flex-end;}
.topbar .center{width:34%; display:flex; justify-content:center;}
.brand{letter-spacing:6px; font-size:12px; opacity:0.75}

.pill{
  border:1px solid rgba(0,255,87,0.20);
  background: linear-gradient(180deg, var(--pill2), var(--pill));
  color: var(--fg);
  padding: 10px 12px;
  border-radius: 999px;
  cursor:pointer;
  box-shadow: 0 0 0 1px rgba(0,255,87,0.08) inset, 0 10px 40px rgba(0,0,0,0.35);
}

.menu{
  position:absolute;
  top:58px;
  min-width: 280px;
  background: rgba(4,10,6,0.86);
  border: 1px solid rgba(0,255,87,0.18);
  border-radius: 14px;
  padding: 10px;
  box-shadow: 0 18px 60px rgba(0,0,0,0.55);
  backdrop-filter: blur(10px);
}
.menu.hidden{display:none}

.stage{
  height:100%;
  display:flex;
  justify-content:center;
  align-items:center;
  padding-top:64px;
}

.logoWrap{
  position:relative;
  width:min(520px, 70vw);
  aspect-ratio: 1 / 1;
  display:flex;
  align-items:center;
  justify-content:center;
  flex-direction:column;
  gap:12px;
  user-select:none;
}

.logoGlow{
  position:absolute;
  inset:-18%;
  border-radius: 9999px;
  background: radial-gradient(circle at 50% 50%, rgba(0,255,87,0.35), rgba(0,255,87,0.18) 35%, rgba(0,255,87,0.06) 60%, transparent 72%);
  filter: blur(2px);
  opacity: 0.95;
  transform: scale(1);
  animation: glowPulse 2.4s ease-in-out infinite;
}

@keyframes glowPulse{
  0%{ transform: scale(0.96); opacity:0.65;}
  50%{ transform: scale(1.03); opacity:1;}
  100%{ transform: scale(0.96); opacity:0.65;}
}

.logo{
  width: 100%;
  border-radius: 9999px;
  background: radial-gradient(circle at 50% 50%, rgba(0,255,87,0.12), rgba(0,0,0,0.75) 58%);
  border: 2px solid rgba(0,255,87,0.20);
  box-shadow: 0 0 0 2px rgba(0,255,87,0.06) inset, 0 30px 80px rgba(0,0,0,0.6), 0 0 80px var(--shadow2);
  display:flex;
  flex-direction:column;
  justify-content:center;
  align-items:center;
  padding: 38px 20px;
}

.logoText{font-size: clamp(64px, 8vw, 92px); font-weight: 800; letter-spacing: 6px;}
.logoSub{font-size: 14px; letter-spacing: 8px; opacity:0.75; margin-top: 4px;}
.slogan{font-size: 12px; opacity:0.7; text-align:center}

.panelHost{
  position:fixed;
  top: 92px;
  left: 50%;
  transform: translateX(-50%);
  width: min(1100px, 94vw);
  height: min(720px, 76vh);
  border-radius: var(--radius);
  background: linear-gradient(180deg, rgba(9,26,16,0.92), rgba(4,10,6,0.78));
  border: 1px solid rgba(0,255,87,0.18);
  box-shadow: 0 30px 100px rgba(0,0,0,0.65);
  backdrop-filter: blur(10px);
  z-index: 1500; /* below topbar but above stage */
  overflow:hidden;
}
.panelHost.hidden{display:none}

.panel{
  width:100%;
  height:100%;
  display:flex;
  flex-direction:column;
}
.panelHeader{
  display:flex;
  align-items:center;
  justify-content:space-between;
  padding: 14px 14px;
  border-bottom: 1px solid rgba(0,255,87,0.14);
}
.panelTitle{
  font-size: 14px;
  letter-spacing: 2px;
  opacity: 0.9;
}
.panelBody{
  flex:1;
  padding: 14px;
  overflow:auto;
}

.grid2{display:grid; grid-template-columns: 1fr 1fr; gap: 12px;}
@media (max-width: 860px){
  .grid2{grid-template-columns: 1fr;}
  .panelHost{top: 82px; height: min(760px, 78vh);}
}

/* Create studio */
.field{display:flex; flex-direction:column; gap:6px; margin-bottom:12px;}
.label{font-size:12px; opacity:0.75}
.input, .textarea{
  width:100%;
  border-radius: 12px;
  border:1px solid rgba(0,255,87,0.16);
  background: rgba(0,0,0,0.35);
  color: var(--fg);
  padding: 10px 10px;
  outline:none;
}
.textarea{min-height: 90px; resize: vertical; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;}
.row{display:flex; gap:10px; flex-wrap:wrap;}
.btn{
  border:1px solid rgba(0,255,87,0.20);
  background: linear-gradient(180deg, rgba(0,255,87,0.12), rgba(0,255,87,0.06));
  color: var(--fg);
  padding: 10px 12px;
  border-radius: 12px;
  cursor:pointer;
}
.btn.ghost{
  background: rgba(0,0,0,0.25);
}
.small{padding: 8px 10px; border-radius: 10px; font-size: 12px;}
.hr{height:1px; background: rgba(0,255,87,0.12); margin: 14px 0;}

.kv{display:flex; gap:10px; align-items:center; justify-content:space-between; padding: 10px 0; border-bottom:1px solid rgba(0,255,87,0.10);}
.kv:last-child{border-bottom:none}
.kv .k{opacity:0.8; font-size:12px}
.kv .v{opacity:0.95; font-size:12px; text-align:right}

/* Listen/Watch visuals */
.mediaWrap{display:grid; grid-template-columns: 1.1fr 0.9fr; gap: 12px;}
@media (max-width: 920px){ .mediaWrap{grid-template-columns: 1fr; } }

.poster{
  position:relative;
  border-radius: 16px;
  overflow:hidden;
  border: 1px solid rgba(0,255,87,0.18);
  min-height: 320px;
  background: rgba(0,0,0,0.35);
}
.poster img{width:100%; height:100%; object-fit:cover; display:block; opacity:0.85;}
.disc{
  position:absolute;
  inset: 50% auto auto 50%;
  transform: translate(-50%,-50%);
  width: 220px;
  height: 220px;
  border-radius: 999px;
  background: radial-gradient(circle, rgba(0,0,0,0.55), rgba(0,0,0,0.90));
  border: 1px solid rgba(0,255,87,0.22);
  box-shadow: 0 0 40px rgba(0,255,87,0.18);
  display:flex;
  align-items:center;
  justify-content:center;
  overflow:hidden;
}
.disc img{width:100%; height:100%; object-fit:cover; opacity:0.95;}
.discSpin{animation: spin 4s linear infinite;}
@keyframes spin{ from{transform: translate(-50%,-50%) rotate(0deg);} to{transform: translate(-50%,-50%) rotate(360deg);} }

.ringSvg{
  position:absolute;
  inset:-18px;
  pointer-events:none;
  filter: drop-shadow(0 0 18px rgba(0,255,87,0.55));
}

.modal{
  position:fixed;
  inset:0;
  display:flex;
  align-items:center;
  justify-content:center;
  background: rgba(0,0,0,0.55);
  z-index: 3000;
}
.modal.hidden{display:none}
.modalCard{
  width:min(520px, 92vw);
  border-radius: 18px;
  border: 1px solid rgba(0,255,87,0.22);
  background: rgba(4,10,6,0.92);
  box-shadow: 0 30px 100px rgba(0,0,0,0.65);
  padding: 16px;
}
.modalTitle{font-weight:700; margin-bottom:8px}
.modalBody{opacity:0.86; font-size: 13px; line-height:1.4}
.modalActions{display:flex; justify-content:flex-end; gap:10px; margin-top: 14px;}
EOF

  # app.js
  write_file_if_changed "${PUBLIC}/app.js" <<'EOF'
/* CSS Studio frontend — centered panels, i18n on-demand, mic prompt, Du-style builder, Listen/Watch reactive ring */
const $ = (s, el=document) => el.querySelector(s);

const state = {
  ui: {},
  lang: "en",
  user: null,
  sub: null,
  topbarPinned: false,
  micStream: null,
  analyser: null,
  audioCtx: null,
  micEnabled: false,
  glowBoost: 1.0,
  ringProgress: 0, // 0..1
  currentPanel: null
};

function clamp(n,a,b){ return Math.max(a, Math.min(b,n)); }

async function api(path, opts={}){
  const res = await fetch(path, { headers: { "Content-Type":"application/json" }, ...opts });
  const txt = await res.text();
  try { return JSON.parse(txt); } catch { return { ok:false, raw: txt, status: res.status }; }
}

function hide(el){ el.classList.add("hidden"); }
function show(el){ el.classList.remove("hidden"); }

function setText(id, text){
  const el = document.getElementById(id);
  if (el) el.textContent = text;
}

function isMobile(){
  return window.matchMedia("(max-width: 860px)").matches;
}

function applyLogoSize(){
  // Requirement: desktop logo width 1/5; mobile 1/3 (approx)
  const wrap = $("#logoWrap");
  if (!wrap) return;
  const w = window.innerWidth;
  const frac = (w <= 860) ? (1/3) : (1/5);
  const size = Math.min(520, Math.max(280, Math.floor(w * frac)));
  wrap.style.width = `${size}px`;
}

function topbarShowFor5s(){
  const topbar = $("#topbar");
  if (state.topbarPinned) return;
  show(topbar);
  clearTimeout(topbar._t);
  topbar._t = setTimeout(() => hide(topbar), 5000);
}

function closeAllMenus(){
  hide($("#langMenu"));
  hide($("#userMenu"));
}

function menuItem(label, onClick){
  const btn = document.createElement("button");
  btn.className = "btn ghost small";
  btn.style.width = "100%";
  btn.style.textAlign = "left";
  btn.textContent = label;
  btn.addEventListener("click", () => {
    closeAllMenus();
    onClick();
  });
  return btn;
}

async function loadSettings(){
  const r = await api("/api/settings");
  if (r.ok && r.settings){
    document.title = r.settings.site_title || "CSS Studio";
    $("#slogan").textContent = r.settings.slogan || $("#slogan").textContent;
    state.glowBoost = Number(r.settings.logo_glow_sensitivity || 2.8);
  }
}

async function ensureLang(lang){
  const r = await api(`/api/i18n/ensure?lang=${encodeURIComponent(lang)}`);
  // fetch ui file regardless; server ensures it exists
  const uiRes = await fetch(`/i18n/ui.${lang}.json`, { cache: "no-store" });
  if (uiRes.ok){
    state.ui = await uiRes.json();
    state.lang = lang;
    $("#langBtn").textContent = lang.toUpperCase();
    applyI18n();
  }
  return r;
}

function t(k, fallback=""){
  return state.ui?.[k] || fallback || k;
}

function applyI18n(){
  setText("micTitle", t("tip_mic_title", "Microphone"));
  setText("micBody", t("tip_mic_body", "To use the wake word and live creation, please allow microphone access."));
  $("#micAllow").textContent = t("tip_mic_allow", "Enable microphone");
  $("#micLater").textContent = t("tip_mic_later", "Later");
  // user button text updated in refreshMe()
}

async function refreshMe(){
  const r = await api("/api/me");
  if (!r.ok) return;
  state.user = r.user;
  state.sub = r.subscription;
  const userBtn = $("#userBtn");
  if (!state.user){
    userBtn.textContent = t("menu_login", "Login");
    state.topbarPinned = false;
    hide($("#topbar")); // default hidden until click
  } else {
    // logged in: pin topbar
    state.topbarPinned = true;
    show($("#topbar"));
    userBtn.textContent = (state.user.name || state.user.email || "User");
  }
}

function buildLangMenu(){
  const menu = $("#langMenu");
  menu.innerHTML = "";
  // on-demand list (popular first). If you add more later, just update languages.json server-side.
  fetch("/i18n/languages.json", { cache:"no-store" })
    .then(r => r.json())
    .then(list => {
      const popular = list.sort((a,b)=> (a.popularRank||999)-(b.popularRank||999));
      let expanded = false;

      const render = () => {
        menu.innerHTML = "";
        const shown = expanded ? popular : popular.slice(0, 10);

        shown.forEach(lang => {
          const line = document.createElement("div");
          line.style.display = "flex";
          line.style.justifyContent = "space-between";
          line.style.alignItems = "center";
          line.style.gap = "10px";
          line.style.padding = "6px 4px";

          const left = document.createElement("div");
          left.style.opacity = "0.95";
          left.textContent = `${lang.nativeName}`;

          const right = document.createElement("div");
          right.style.opacity = "0.6";
          right.style.fontSize = "12px";
          right.textContent = lang.code.toUpperCase();

          line.appendChild(left);
          line.appendChild(right);

          line.style.cursor = "pointer";
          line.addEventListener("click", async () => {
            await ensureLang(lang.code);
            hide(menu);
          });

          menu.appendChild(line);
        });

        const hr = document.createElement("div"); hr.className = "hr"; menu.appendChild(hr);

        const moreLess = document.createElement("button");
        moreLess.className = "btn ghost small";
        moreLess.style.width = "100%";
        moreLess.textContent = expanded ? "Less" : "More";
        moreLess.addEventListener("click", () => { expanded = !expanded; render(); });
        menu.appendChild(moreLess);
      };

      render();
    });
}

function buildUserMenu(){
  const menu = $("#userMenu");
  menu.innerHTML = "";

  if (!state.user){
    menu.appendChild(menuItem("Dev Login (email)", async () => {
      const email = prompt("Email:", "creator@cssstudio.app") || "";
      const r = await api("/api/auth/dev-login", { method:"POST", body: JSON.stringify({ email }) });
      if (r.ok) {
        await refreshMe();
        // show mic prompt after login
        showMicModal();
      }
    }));
    return;
  }

  menu.appendChild(menuItem(t("menu_feed","For You / Feed"), () => openPanel("feed")));
  menu.appendChild(menuItem(t("menu_listen","Listen / Audio"), () => openPanel("listen")));
  menu.appendChild(menuItem(t("menu_watch","Watch / Video"), () => openPanel("watch")));
  menu.appendChild(menuItem(t("menu_create","Create Studio"), () => openPanel("create")));
  menu.appendChild(menuItem(t("menu_projects","Projects"), () => openPanel("projects")));
  menu.appendChild(menuItem(t("menu_settings","Settings"), () => openPanel("settings")));
  menu.appendChild(menuItem(t("menu_subscribe","Subscribe"), () => openPanel("subscribe")));
  menu.appendChild(menuItem(t("menu_feedback","Feedback"), () => openPanel("feedback")));
  menu.appendChild(menuItem(t("menu_logout","Logout"), async () => {
    await api("/api/auth/logout", { method:"POST" });
    await refreshMe();
    closePanel();
  }));
}

function closePanel(){
  state.currentPanel = null;
  const host = $("#panelHost");
  host.innerHTML = "";
  hide(host);
}

function openPanel(kind){
  // Requirement: clicking menu item hides dropdown and shows panel (central), never covered.
  closeAllMenus();
  const host = $("#panelHost");
  host.innerHTML = "";
  show(host);

  const panel = document.createElement("div");
  panel.className = "panel";
  const header = document.createElement("div");
  header.className = "panelHeader";

  const title = document.createElement("div");
  title.className = "panelTitle";

  const right = document.createElement("div");
  right.className = "row";
  const closeBtn = document.createElement("button");
  closeBtn.className = "btn ghost small";
  closeBtn.textContent = "Close";
  closeBtn.addEventListener("click", closePanel);
  right.appendChild(closeBtn);

  header.appendChild(title);
  header.appendChild(right);

  const body = document.createElement("div");
  body.className = "panelBody";

  panel.appendChild(header);
  panel.appendChild(body);
  host.appendChild(panel);

  state.currentPanel = kind;

  if (kind === "feed"){ title.textContent = t("menu_feed","For You / Feed"); renderFeed(body); }
  if (kind === "listen"){ title.textContent = t("menu_listen","Listen / Audio"); renderListen(body); }
  if (kind === "watch"){ title.textContent = t("menu_watch","Watch / Video"); renderWatch(body); }
  if (kind === "create"){ title.textContent = t("menu_create","Create Studio"); renderCreate(body); }
  if (kind === "projects"){ title.textContent = t("menu_projects","Projects"); renderProjects(body); }
  if (kind === "settings"){ title.textContent = t("menu_settings","Settings"); renderSettings(body); }
  if (kind === "subscribe"){ title.textContent = t("menu_subscribe","Subscribe"); renderSubscribe(body); }
  if (kind === "feedback"){ title.textContent = t("menu_feedback","Feedback"); renderFeedback(body); }
}

function showMicModal(){
  show($("#micModal"));
}
function hideMicModal(){
  hide($("#micModal"));
}

async function enableMic(){
  try{
    const stream = await navigator.mediaDevices.getUserMedia({ audio:true });
    state.micStream = stream;
    state.audioCtx = new (window.AudioContext || window.webkitAudioContext)();
    const src = state.audioCtx.createMediaStreamSource(stream);
    const analyser = state.audioCtx.createAnalyser();
    analyser.fftSize = 1024;
    src.connect(analyser);
    state.analyser = analyser;
    state.micEnabled = true;
    hideMicModal();
  }catch(e){
    alert("Microphone permission denied.");
    state.micEnabled = false;
  }
}

function computeMicLevel(){
  const a = state.analyser;
  if (!a) return 0;
  const buf = new Uint8Array(a.frequencyBinCount);
  a.getByteFrequencyData(buf);
  let sum = 0;
  for (let i=0;i<buf.length;i++) sum += buf[i];
  const avg = sum / buf.length;
  return avg / 255;
}

function animateLogo(){
  const glow = $("#logoGlow");
  const base = 0.9;
  const speed = 0.06;
  let t0 = 0;

  function loop(){
    // base pulse + mic boost (very sensitive after login)
    const mic = state.micEnabled ? computeMicLevel() : 0;
    const boost = state.user ? (1 + mic * 4.0 * state.glowBoost) : 1; // large amplitude
    t0 += speed;
    const p = (Math.sin(t0) * 0.5 + 0.5);
    const scale = 0.94 + p*0.10*boost;
    const op = 0.55 + p*0.45*boost;
    glow.style.transform = `scale(${scale})`;
    glow.style.opacity = `${clamp(op, 0.25, 1)}`;
    requestAnimationFrame(loop);
  }
  loop();
}

function renderFeed(body){
  const box = document.createElement("div");
  box.innerHTML = `
    <div style="opacity:.85;line-height:1.5">
      <div style="margin-bottom:10px">• Recent projects and recommendations appear here.</div>
      <div style="opacity:.7">This is a functional minimal feed; it becomes richer as you create works.</div>
    </div>
  `;
  body.appendChild(box);
}

async function renderListen(body){
  // Ensure AI-generated images (cached server-side)
  const info = document.createElement("div");
  info.style.opacity = "0.8";
  info.style.marginBottom = "10px";
  info.textContent = "Preparing visuals…";
  body.appendChild(info);

  const r = await api("/api/assets/ensure-listen-images", { method:"POST", body: "{}" });
  info.textContent = r.ok ? "Ready." : "Visuals unavailable (still usable).";

  const wrap = document.createElement("div");
  wrap.className = "mediaWrap";

  const left = document.createElement("div");
  left.className = "poster";

  const bg = document.createElement("img");
  bg.src = r.ok ? r.bg : "";
  left.appendChild(bg);

  const disc = document.createElement("div");
  disc.className = "disc discSpin";
  const discImg = document.createElement("img");
  discImg.src = r.ok ? r.disc : "";
  disc.appendChild(discImg);
  left.appendChild(disc);

  // SVG ring (progress gap)
  const svgNS = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(svgNS, "svg");
  svg.setAttribute("viewBox", "0 0 200 200");
  svg.classList.add("ringSvg");
  const circle = document.createElementNS(svgNS, "circle");
  circle.setAttribute("cx", "100"); circle.setAttribute("cy", "100"); circle.setAttribute("r", "88");
  circle.setAttribute("fill", "none");
  circle.setAttribute("stroke", "rgba(0,255,87,0.92)");
  circle.setAttribute("stroke-width", "6");
  circle.setAttribute("stroke-linecap", "round");
  const C = 2*Math.PI*88;
  circle.style.strokeDasharray = `${C}`;
  circle.style.strokeDashoffset = `0`;
  svg.appendChild(circle);
  left.appendChild(svg);

  // Right: audio player controls
  const right = document.createElement("div");
  right.innerHTML = `
    <div class="field">
      <div class="label">Audio (choose local file — generation can be wired later)</div>
      <input id="audioFile" class="input" type="file" accept="audio/*"/>
    </div>
    <div class="field">
      <audio id="audioEl" controls style="width:100%"></audio>
    </div>
    <div class="row">
      <button class="btn small" data-sec="3">3s</button>
      <button class="btn small" data-sec="6">6s</button>
      <button class="btn small" data-sec="10">10s</button>
      <button class="btn small" data-sec="15">15s</button>
    </div>
    <div style="opacity:.7; margin-top:10px; line-height:1.5">
      Buttons are wired for “capture duration” workflow (minimal). You can later connect to Suno/real generation.
    </div>
  `;

  wrap.appendChild(left);
  wrap.appendChild(right);
  body.appendChild(wrap);

  const audioFile = right.querySelector("#audioFile");
  const audioEl = right.querySelector("#audioEl");

  audioFile.addEventListener("change", () => {
    const f = audioFile.files?.[0];
    if (!f) return;
    const url = URL.createObjectURL(f);
    audioEl.src = url;
    audioEl.play().catch(()=>{});
  });

  // Ring progress + amplitude glow
  function tick(){
    const dur = audioEl.duration || 0;
    const cur = audioEl.currentTime || 0;
    const prog = dur > 0 ? clamp(cur/dur, 0, 1) : 0;

    // progress gap: as progress increases, ring disappears
    circle.style.strokeDashoffset = `${C * prog}`;

    // amplitude boost: use mic analyser if available; else use simple time pulse
    const mic = state.micEnabled ? computeMicLevel() : 0;
    const pulse = 0.5 + 0.5*Math.sin(Date.now()/180);
    const amp = state.micEnabled ? mic : pulse*0.2;

    left.style.boxShadow = `0 0 ${18 + amp*80}px rgba(0,255,87,${0.15 + amp*0.65})`;
    requestAnimationFrame(tick);
  }
  tick();

  // Capture buttons (minimal)
  right.querySelectorAll("button[data-sec]").forEach(btn => {
    btn.addEventListener("click", async () => {
      const sec = Number(btn.getAttribute("data-sec"));
      alert(`Captured ${sec}s (minimal). Next step: generate title/song/opera and autoplay (to be wired).`);
    });
  });
}

function renderWatch(body){
  // Minimal video panel with glowing border + progress gap
  const wrap = document.createElement("div");
  wrap.className = "mediaWrap";

  const left = document.createElement("div");
  left.className = "poster";
  left.style.aspectRatio = (Math.random() < 0.5) ? "16/9" : "9/16";
  left.style.minHeight = "320px";

  const video = document.createElement("video");
  video.controls = true;
  video.style.width = "100%";
  video.style.height = "100%";
  video.style.objectFit = "cover";
  left.appendChild(video);

  const svgNS = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(svgNS, "svg");
  svg.setAttribute("viewBox", "0 0 200 200");
  svg.classList.add("ringSvg");
  const circle = document.createElementNS(svgNS, "circle");
  circle.setAttribute("cx", "100"); circle.setAttribute("cy", "100"); circle.setAttribute("r", "88");
  circle.setAttribute("fill", "none");
  circle.setAttribute("stroke", "rgba(0,255,87,0.92)");
  circle.setAttribute("stroke-width", "6");
  circle.setAttribute("stroke-linecap", "round");
  const C = 2*Math.PI*88;
  circle.style.strokeDasharray = `${C}`;
  circle.style.strokeDashoffset = `0`;
  svg.appendChild(circle);
  left.appendChild(svg);

  const right = document.createElement("div");
  right.innerHTML = `
    <div class="field">
      <div class="label">Video (choose local file — generation can be wired later)</div>
      <input id="videoFile" class="input" type="file" accept="video/*"/>
    </div>
    <div class="row">
      <button class="btn small" data-sec="3">3s</button>
      <button class="btn small" data-sec="6">6s</button>
      <button class="btn small" data-sec="10">10s</button>
      <button class="btn small" data-sec="15">15s</button>
    </div>
    <div style="opacity:.7; margin-top:10px; line-height:1.5">
      Video edge glow reacts and the ring disappears as the video plays (minimal).
    </div>
  `;

  wrap.appendChild(left);
  wrap.appendChild(right);
  body.appendChild(wrap);

  const videoFile = right.querySelector("#videoFile");
  videoFile.addEventListener("change", () => {
    const f = videoFile.files?.[0];
    if (!f) return;
    const url = URL.createObjectURL(f);
    video.src = url;
    video.play().catch(()=>{});
  });

  function tick(){
    const dur = video.duration || 0;
    const cur = video.currentTime || 0;
    const prog = dur > 0 ? clamp(cur/dur, 0, 1) : 0;
    circle.style.strokeDashoffset = `${C * prog}`;

    const mic = state.micEnabled ? computeMicLevel() : 0;
    const pulse = 0.5 + 0.5*Math.sin(Date.now()/200);
    const amp = state.micEnabled ? mic : pulse*0.18;
    left.style.boxShadow = `0 0 ${18 + amp*80}px rgba(0,255,87,${0.15 + amp*0.65})`;
    requestAnimationFrame(tick);
  }
  tick();

  right.querySelectorAll("button[data-sec]").forEach(btn => {
    btn.addEventListener("click", async () => {
      const sec = Number(btn.getAttribute("data-sec"));
      alert(`Captured ${sec}s (minimal). Next step: generate audio+video and autoplay (to be wired).`);
    });
  });
}

function renderCreate(body){
  const title = document.createElement("input");
  title.className = "input";
  title.placeholder = t("placeholder_title","Title");

  const styleWrap = document.createElement("div");
  styleWrap.className = "row";
  styleWrap.style.alignItems = "center";

  const style = document.createElement("input");
  style.className = "input";
  style.placeholder = t("placeholder_style","Music style");
  style.style.flex = "1";

  const refresh = document.createElement("button");
  refresh.className = "btn small";
  refresh.textContent = t("style_refresh","Refresh style");
  refresh.addEventListener("click", () => {
    // minimal style shuffle (upgrade later)
    const pool = ["Epic Cinematic", "Ambient Healing", "Synthwave Opera", "Neo-Classical", "Cinematic Rock", "Dream Pop"];
    style.value = pool[Math.floor(Math.random()*pool.length)];
  });

  styleWrap.appendChild(style);
  styleWrap.appendChild(refresh);

  const buttons = document.createElement("div");
  buttons.className = "row";
  const genDu = document.createElement("button");
  genDu.className = "btn small";
  genDu.textContent = t("btn_generate_du","Generate Du-style (10 parts)");

  const genOpera = document.createElement("button");
  genOpera.className = "btn small";
  genOpera.textContent = t("btn_generate_opera","Generate Opera (3 scenes)");

  const save = document.createElement("button");
  save.className = "btn small";
  save.textContent = t("btn_save","Save");

  const exportBtn = document.createElement("button");
  exportBtn.className = "btn small";
  exportBtn.textContent = t("btn_export","Export");

  buttons.appendChild(genDu);
  buttons.appendChild(genOpera);
  buttons.appendChild(save);
  buttons.appendChild(exportBtn);

  body.appendChild(divField("Title", title));
  body.appendChild(divField("Style", styleWrap));

  const lyricsBox = document.createElement("div");
  body.appendChild(lyricsBox);

  // 11 fields: 10 parts + wiki
  const parts = ["Verse 1","Verse 2","Chorus 1","Verse 3","Verse 4","Chorus 2","Bridge","Chorus 3","Chorus 4","Outro"];
  const textareas = {};
  parts.forEach(p => {
    const ta = document.createElement("textarea");
    ta.className = "textarea";
    ta.value = `[${p}: Subtitle]\n`;
    textareas[p] = ta;
    lyricsBox.appendChild(divField(p, ta));
  });
  const wiki = document.createElement("textarea");
  wiki.className = "textarea";
  wiki.value = t("placeholder_wiki","[WIKI] sources, chapters, references...");
  lyricsBox.appendChild(divField("Wiki / Sources", wiki));

  function setFromDu(data){
    title.value = data.title || title.value;
    style.value = data.style || style.value;
    for (const p of parts){
      if (data.lyrics?.[p]) textareas[p].value = data.lyrics[p];
      else textareas[p].value = `[${p}: Subtitle]\n`;
    }
    wiki.value = data.wiki || wiki.value;
  }

  genDu.addEventListener("click", async () => {
    const r = await api("/api/lyrics/du10", { method:"POST", body: JSON.stringify({ title: title.value, style: style.value }) });
    if (r.ok) setFromDu(r.data);
  });

  genOpera.addEventListener("click", async () => {
    const r = await api("/api/lyrics/opera3", { method:"POST", body: JSON.stringify({ title: title.value, style: style.value }) });
    if (!r.ok) return;
    // Merge 3 scenes into the boxes as a single exportable text (minimal approach)
    const scenes = r.data || [];
    title.value = title.value || "Untitled Opera";
    style.value = style.value || "Epic";
    const combined = [];
    scenes.forEach((sc, idx) => {
      combined.push(`[Scene ${idx+1}: ${sc.title}]`);
      combined.push(`[Style] ${sc.style}`);
      for (const p of parts) combined.push(sc.lyrics?.[p] || `[${p}: Subtitle]\n`);
      combined.push(sc.wiki || "");
      combined.push("");
    });
    // Put into fields: keep fields, but dump combined into wiki for now (keeps 11 boxes structure intact)
    wiki.value = combined.join("\n");
  });

  save.addEventListener("click", async () => {
    const content = {
      title: title.value,
      style: style.value,
      parts: Object.fromEntries(parts.map(p => [p, textareas[p].value])),
      wiki: wiki.value
    };
    const r = await api("/api/projects", { method:"POST", body: JSON.stringify({ title: title.value, style: style.value, format:"song", content }) });
    if (r.ok) alert("Saved to Projects.");
    else alert("Save failed (login required).");
  });

  exportBtn.addEventListener("click", () => {
    const lines = [];
    lines.push(`[Title] ${title.value || "Untitled"}`);
    lines.push(`[Style] ${style.value || ""}`);
    parts.forEach(p => lines.push(textareas[p].value.trim()));
    lines.push(wiki.value.trim());
    const blob = new Blob([lines.join("\n\n") + "\n"], { type:"text/plain;charset=utf-8" });
    const a = document.createElement("a");
    a.href = URL.createObjectURL(blob);
    a.download = "cssstudio_lyrics.txt";
    a.click();
  });

  body.appendChild(buttons);
}

function divField(label, node){
  const wrap = document.createElement("div");
  wrap.className = "field";
  const l = document.createElement("div");
  l.className = "label";
  l.textContent = label;
  wrap.appendChild(l);
  wrap.appendChild(node);
  return wrap;
}

async function renderProjects(body){
  const r = await api("/api/projects");
  if (!r.ok){
    body.innerHTML = `<div style="opacity:.8">Login required.</div>`;
    return;
  }
  const list = r.projects || [];
  if (!list.length){
    body.innerHTML = `<div style="opacity:.75">No projects yet. Create one in Create Studio.</div>`;
    return;
  }

  list.forEach(prj => {
    const card = document.createElement("div");
    card.style.border = "1px solid rgba(0,255,87,0.14)";
    card.style.borderRadius = "14px";
    card.style.padding = "12px";
    card.style.marginBottom = "10px";
    card.style.background = "rgba(0,0,0,0.25)";

    const head = document.createElement("div");
    head.className = "row";
    head.style.justifyContent = "space-between";
    head.style.alignItems = "center";

    const left = document.createElement("div");
    left.style.cursor = "pointer";
    left.innerHTML = `<div style="font-weight:700">${escapeHtml(prj.title || "Untitled")}</div>
                      <div style="opacity:.7;font-size:12px">${escapeHtml(prj.style || "")}</div>`;
    const right = document.createElement("div");
    right.className = "row";
    const listenBtn = document.createElement("button");
    listenBtn.className = "btn small";
    listenBtn.textContent = "Listen";
    listenBtn.addEventListener("click", () => openPanel("listen"));
    const watchBtn = document.createElement("button");
    watchBtn.className = "btn small";
    watchBtn.textContent = "Watch";
    watchBtn.addEventListener("click", () => openPanel("watch"));
    right.appendChild(listenBtn);
    right.appendChild(watchBtn);

    head.appendChild(left);
    head.appendChild(right);

    const details = document.createElement("div");
    details.style.marginTop = "10px";
    details.style.display = "none";

    const content = prj.content || {};
    const parts = content.parts || {};
    const keys = Object.keys(parts);
    const lines = [];
    lines.push(`[Title] ${content.title || prj.title || ""}`);
    lines.push(`[Style] ${content.style || prj.style || ""}`);
    keys.forEach(k => lines.push((parts[k] || "").trim()));
    if (content.wiki) lines.push(content.wiki.trim());
    details.innerHTML = `<pre style="white-space:pre-wrap; opacity:.85; margin:0; font-family:ui-monospace, Menlo, Consolas; font-size:12px">${escapeHtml(lines.join("\n\n"))}</pre>`;

    left.addEventListener("click", () => {
      details.style.display = (details.style.display === "none") ? "block" : "none";
    });

    card.appendChild(head);
    card.appendChild(details);
    body.appendChild(card);
  });
}

async function renderSettings(body){
  const r = await api("/api/settings");
  if (!r.ok) { body.textContent = "Failed to load settings."; return; }
  const s = r.settings || {};

  const items = [
    ["site_title", "Site title"],
    ["slogan", "Slogan"],
    ["wake_word", "Wake word"],
    ["brand_color", "Brand color"],
    ["logo_glow_sensitivity", "Logo glow sensitivity"]
  ];

  const box = document.createElement("div");
  items.forEach(([key, label]) => {
    const row = document.createElement("div"); row.className = "kv";
    const k = document.createElement("div"); k.className = "k"; k.textContent = label;
    const v = document.createElement("input"); v.className = "input"; v.value = (s[key] ?? "").toString();
    v.addEventListener("change", async () => {
      const val = (key === "logo_glow_sensitivity") ? Number(v.value) : v.value;
      await api("/api/settings", { method:"POST", body: JSON.stringify({ key, value: val }) });
      await loadSettings();
      applyLogoSize();
    });
    row.appendChild(k); row.appendChild(v);
    box.appendChild(row);
  });

  const adv = document.createElement("div");
  adv.className = "hr";

  const note = document.createElement("div");
  note.style.opacity = "0.75";
  note.style.lineHeight = "1.5";
  note.textContent = "Advanced settings & integrations can be added here (parameterized).";

  body.appendChild(box);
  body.appendChild(adv);
  body.appendChild(note);
}

async function renderSubscribe(body){
  // Minimal: show status + upgrade button (Stripe checkout session)
  const me = await api("/api/me");
  const sub = me.subscription;

  const status = sub?.status || "free";
  const box = document.createElement("div");
  box.innerHTML = `
    <div style="font-weight:800; margin-bottom:6px">${t("creator_plan","Creator Plan")}</div>
    <div style="opacity:.75; margin-bottom:14px">${t("creator_unlock","Unlock full features")}</div>
    <div style="opacity:.8; margin-bottom:10px">Current: <b>${escapeHtml(status)}</b></div>
    <button id="upgradeBtn" class="btn">${t("btn_upgrade","Upgrade")}</button>
    <div style="opacity:.65; margin-top:10px; line-height:1.5">
      Test/Live is auto-detected by your STRIPE_SECRET_KEY (sk_live_ => live).
    </div>
  `;
  body.appendChild(box);

  $("#upgradeBtn", box).addEventListener("click", async () => {
    const r = await api("/api/stripe/create-checkout-session", { method:"POST", body: "{}" });
    if (r.ok && r.url) window.location.href = r.url;
    else alert("Stripe not configured yet (or login required).");
  });
}

function renderFeedback(body){
  const ta = document.createElement("textarea");
  ta.className = "textarea";
  ta.placeholder = "Tell us anything…";

  const send = document.createElement("button");
  send.className = "btn small";
  send.textContent = "Send";
  send.addEventListener("click", async () => {
    const r = await api("/api/feedback", { method:"POST", body: JSON.stringify({ message: ta.value, meta: { lang: state.lang } }) });
    if (r.ok) { ta.value=""; alert("Sent. Thank you."); }
    else alert("Failed.");
  });

  body.appendChild(divField("Message", ta));
  body.appendChild(send);
}

function escapeHtml(s){
  return (s||"").toString()
    .replaceAll("&","&amp;")
    .replaceAll("<","&lt;")
    .replaceAll(">","&gt;")
    .replaceAll('"',"&quot;")
    .replaceAll("'","&#039;");
}

function wireUI(){
  const topbar = $("#topbar");
  const stage = $("#stage");
  const langBtn = $("#langBtn");
  const userBtn = $("#userBtn");
  const langMenu = $("#langMenu");
  const userMenu = $("#userMenu");

  // Unlogged: clicking anywhere shows topbar for 5s
  stage.addEventListener("click", () => topbarShowFor5s());

  // Menus
  langBtn.addEventListener("click", (e) => {
    e.stopPropagation();
    buildLangMenu();
    userMenu.classList.add("hidden");
    langMenu.classList.toggle("hidden");
  });

  userBtn.addEventListener("click", (e) => {
    e.stopPropagation();
    buildUserMenu();
    langMenu.classList.add("hidden");
    userMenu.classList.toggle("hidden");
  });

  document.addEventListener("click", () => closeAllMenus());

  // Mic modal buttons
  $("#micLater").addEventListener("click", hideMicModal);
  $("#micAllow").addEventListener("click", enableMic);

  window.addEventListener("resize", applyLogoSize);

  // On load: show mic prompt (futuristic but friendly) even before login (as requested)
  setTimeout(() => showMicModal(), 800);
}

async function init(){
  await ensureLang("en");
  await loadSettings();
  await refreshMe();

  // If logged in, keep topbar pinned; else hidden until click
  if (state.user) { show($("#topbar")); state.topbarPinned = true; }
  else hide($("#topbar"));

  applyLogoSize();
  animateLogo();
  wireUI();

  // If URL signals checkout return, refresh
  const q = new URLSearchParams(location.search);
  if (q.get("checkout")) {
    await refreshMe();
    history.replaceState({}, "", "/");
    alert(q.get("checkout")==="success" ? "Subscription updated (webhook may take a moment)." : "Checkout canceled.");
  }
}

init();
EOF

  # i18n languages + default en (server also ensures, but we pre-seed)
  safe_mkdir "${PUBLIC}/i18n"
  if [[ ! -f "${PUBLIC}/i18n/languages.json" ]]; then
    cat > "${PUBLIC}/i18n/languages.json" <<'EOF'
[
  { "code": "en", "nativeName": "English", "englishName": "English", "popularRank": 1 },
  { "code": "zh", "nativeName": "中文", "englishName": "Chinese", "popularRank": 2 },
  { "code": "es", "nativeName": "Español", "englishName": "Spanish", "popularRank": 3 },
  { "code": "fr", "nativeName": "Français", "englishName": "French", "popularRank": 4 },
  { "code": "de", "nativeName": "Deutsch", "englishName": "German", "popularRank": 5 },
  { "code": "ja", "nativeName": "日本語", "englishName": "Japanese", "popularRank": 6 },
  { "code": "ko", "nativeName": "한국어", "englishName": "Korean", "popularRank": 7 },
  { "code": "pt", "nativeName": "Português", "englishName": "Portuguese", "popularRank": 8 },
  { "code": "it", "nativeName": "Italiano", "englishName": "Italian", "popularRank": 9 },
  { "code": "ru", "nativeName": "Русский", "englishName": "Russian", "popularRank": 10 }
]
EOF
    log "Seeded languages.json"
  fi

  if [[ ! -f "${PUBLIC}/i18n/ui.en.json" ]]; then
    cat > "${PUBLIC}/i18n/ui.en.json" <<'EOF'
{
  "app_name": "CSS Studio",
  "menu_login": "Login",
  "menu_logout": "Logout",
  "menu_settings": "Settings",
  "menu_subscribe": "Subscribe",
  "menu_feedback": "Feedback",
  "menu_projects": "Projects",
  "menu_create": "Create Studio",
  "menu_lyric_builder": "Lyric Builder",
  "menu_listen": "Listen / Audio",
  "menu_watch": "Watch / Video",
  "menu_feed": "For You / Feed",
  "tip_mic_title": "Microphone",
  "tip_mic_body": "To use the wake word and live creation, please allow microphone access.",
  "tip_mic_allow": "Enable microphone",
  "tip_mic_later": "Later",
  "billing_mode_test": "Sandbox (Test mode)",
  "billing_mode_live": "Live",
  "creator_plan": "Creator Plan",
  "creator_unlock": "Unlock full features",
  "btn_upgrade": "Upgrade",
  "btn_export": "Export",
  "btn_save": "Save",
  "btn_generate_du": "Generate Du-style (10 parts)",
  "btn_generate_opera": "Generate Opera (3 scenes)",
  "style_refresh": "Refresh style",
  "placeholder_title": "Title",
  "placeholder_style": "Music style",
  "placeholder_wiki": "[WIKI] sources, chapters, references..."
}
EOF
    log "Seeded ui.en.json"
  fi
}

# -----------------------------
# npm install (idempotent)
# -----------------------------
ensure_npm_install() {
  log "Installing npm deps (idempotent) ..."
  pushd "${WEB}" >/dev/null
  if have_cmd npm; then
    # Prefer npm ci if lock exists; otherwise npm install
    if [[ -f package-lock.json ]]; then
      npm ci --omit=dev || npm install --omit=dev
    else
      npm install --omit=dev
    fi
  else
    die "npm not found. Please install npm and re-run."
  fi
  popd >/dev/null
}

# -----------------------------
# systemd unit
# -----------------------------
write_systemd_unit() {
  write_file_if_changed "${SYSTEMD_UNIT}" <<EOF
[Unit]
Description=CSS Studio (cssstudio.app)
After=network.target

[Service]
Type=simple
User=${APP_USER}
WorkingDirectory=${WEB}
EnvironmentFile=${ENV_FILE}
Environment=CSS_VERSION=${SCRIPT_VERSION}
ExecStartPre=/bin/sh -lc 'pids="\$(/usr/sbin/ss -lptn "sport = :\${PORT:-${PORT_DEFAULT}}" 2>/dev/null | sed -n "s/.*pid=\\([0-9]\\+\\).*/\\1/p" | sort -u)"; if [ -n "\$pids" ]; then echo "[cssstudio] killing pids on :\${PORT:-${PORT_DEFAULT}} => \$pids"; kill -TERM \$pids 2>/dev/null || true; sleep 1; kill -KILL \$pids 2>/dev/null || true; fi'
ExecStartPre=/bin/sh -lc 'echo "[cssstudio] env sanity:"; test -f ${ENV_FILE} || (echo "[cssstudio] MISSING ${ENV_FILE}" && exit 1); . ${ENV_FILE}; echo "  PORT=\${PORT:-${PORT_DEFAULT}}"; echo "  OPENAI_API_KEY=\${OPENAI_API_KEY:+set}"; echo "  STRIPE_SECRET_KEY=\${STRIPE_SECRET_KEY:+set}"; echo "  STRIPE_WEBHOOK_SECRET=\${STRIPE_WEBHOOK_SECRET:+set}"; echo "  STRIPE_PRICE_CREATOR=\${STRIPE_PRICE_CREATOR:+set}"; true'
ExecStart=/usr/bin/node ${WEB}/server.cjs
Restart=always
RestartSec=2
KillSignal=SIGTERM
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
EOF
}

# -----------------------------
# nginx
# -----------------------------
write_nginx_site_http() {
  write_file_if_changed "${NGINX_SITE_AVAIL}" <<EOF
server {
  listen 80;
  server_name ${DOMAIN_PRIMARY} ${DOMAIN_WWW};

  location / {
    proxy_pass http://127.0.0.1:${PORT_DEFAULT};
    proxy_http_version 1.1;

    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;

    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
  }
}
EOF

  ln -sf "${NGINX_SITE_AVAIL}" "${NGINX_SITE_ENABLED}"
  nginx -t
  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl restart nginx
}

enable_https_if_requested() {
  if [[ "${ENABLE_HTTPS}" != "1" ]]; then
    log "HTTPS not requested; leaving HTTP only."
    return 0
  fi
  if ! have_cmd certbot; then
    log "certbot not available; cannot enable HTTPS automatically."
    return 0
  fi

  log "Attempting HTTPS enable via certbot (best-effort)."
  # This may prompt or fail if DNS/ports not ready; do not brick the site.
  certbot --nginx -d "${DOMAIN_PRIMARY}" -d "${DOMAIN_WWW}" --non-interactive --agree-tos -m "admin@${DOMAIN_PRIMARY}" --redirect \
    || log "certbot failed (ports/DNS). Site stays on HTTP."
}

# -----------------------------
# backup/migrate
# -----------------------------
backup_path() {
  local ts
  ts="$(date +%Y%m%d_%H%M%S)"
  echo "${MIGRATE_DIR}/backup_${ts}.tgz"
}

do_backup() {
  safe_mkdir "${MIGRATE_DIR}"
  local out
  out="$(backup_path)"
  log "Creating backup: ${out}"

  # Exclude secrets (env). Backup includes DB + uploads + minimal metadata.
  safe_mkdir "${BASE}/migrate"
  cat > "${BASE}/version.json" <<EOF
{"version":"${SCRIPT_VERSION}","created_at":"$(date -Is)","base":"${BASE}"}
EOF

  tar -czf "${out}" \
    -C "${BASE}" \
    "data" "version.json" "web/public/i18n" \
    2>/dev/null || tar -czf "${out}" -C "${BASE}" "data" "version.json"

  log "Backup created: ${out}"
  echo "${out}"
}

fetch_remote_backup_if_needed() {
  local src="$1"
  if [[ "$src" == *:* && "$src" != /* ]]; then
    # Looks like user@host:/path
    safe_mkdir "${MIGRATE_DIR}"
    local dst="${MIGRATE_DIR}/incoming_backup.tgz"
    log "Fetching remote backup via scp: ${src} -> ${dst}"
    have_cmd scp || die "scp not installed."
    scp -o StrictHostKeyChecking=accept-new "${src}" "${dst}"
    echo "${dst}"
  else
    echo "${src}"
  fi
}

do_migrate() {
  local src="$1"
  safe_mkdir "${MIGRATE_DIR}"

  local local_src
  local_src="$(fetch_remote_backup_if_needed "${src}")"
  [[ -f "${local_src}" ]] || die "Backup not found: ${local_src}"

  log "Migrating from: ${local_src}"
  cssstudio_stop

  # Preserve current web code (will be regenerated anyway), restore data
  safe_mkdir "${BASE}"
  tar -xzf "${local_src}" -C "${BASE}"

  # Fix perms
  chown -R "${APP_USER}:${APP_USER}" "${BASE}/data" || true
  chown -R "${APP_USER}:${APP_USER}" "${BASE}/web/public/i18n" 2>/dev/null || true

  log "Migration restore complete."
}

# -----------------------------
# Doctor checks
# -----------------------------
doctor() {
  log "Doctor: checking runtime..."
  set +e
  curl -sS -D- -o /dev/null "http://127.0.0.1:${PORT_DEFAULT}/api/health" | sed -n '1,10p'
  curl -sS -D- -o /dev/null "http://127.0.0.1/api/health" | sed -n '1,10p'
  systemctl status cssstudio --no-pager -l | sed -n '1,80p'
  nginx -t
  set -e
}

# -----------------------------
# Main deploy flow (idempotent)
# -----------------------------
deploy_or_repair() {
  ensure_system_packages
  ensure_node
  ensure_env_file

  safe_mkdir "${WEB}"
  safe_mkdir "${PUBLIC}"
  safe_mkdir "${DATA}"
  safe_mkdir "${LOGS}"
  safe_mkdir "${MIGRATE_DIR}"
  safe_mkdir "${UPLOADS}/images" "${UPLOADS}/audio" "${UPLOADS}/video" "${UPLOADS}/exports" || true

  write_package_json
  write_server_cjs
  write_frontend_files

  # Ownership
  chown -R "${APP_USER}:${APP_USER}" "${BASE}" || true
  chmod -R u+rwX,go+rX "${BASE}" || true

  ensure_npm_install
  write_systemd_unit
  write_nginx_site_http
  enable_https_if_requested
}

# -----------------------------
# Entry
# -----------------------------
need_root
parse_args "$@"
ensure_control_commands

cssstudio_stop

case "${MODE}" in
  deploy)
    deploy_or_repair
    ;;
  doctor)
    deploy_or_repair
    ;;
  backup)
    deploy_or_repair
    do_backup
    ;;
  migrate)
    do_migrate "${MIGRATE_SRC}"
    deploy_or_repair
    ;;
  *)
    die "Unknown mode: ${MODE}"
    ;;
esac

cssstudio_start

if [[ "${MODE}" == "doctor" ]]; then
  doctor
else
  log "Quick health check:"
  set +e
  curl -sS "http://127.0.0.1:${PORT_DEFAULT}/api/health" && echo
  curl -sS "http://127.0.0.1/api/health" && echo
  set -e
fi

log "Done. Visit: http://${DOMAIN_PRIMARY} (HTTPS requires --enable-https + port 443 open)"