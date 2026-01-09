// CSS Studio — web/server.js (Node 18/20, ESM)
// - Express + SQLite (better-sqlite3)
// - Session: signed httpOnly cookie (HMAC) + minimal payload
// - Settings stored in SQLite per-user (user_settings.settings_json)
// - Public static root: ../public
// - App shell: /app (has #app/#stage/#hud markers)
// - Settings API: GET /api/me, POST /api/me/settings

import fs from "fs";
import path from "path";
import crypto from "crypto";
import https from "https";
import querystring from "querystring";
import express from "express";
import Database from "better-sqlite3";
import { fileURLToPath } from "url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const APP_ROOT = path.resolve(__dirname, "..");
const PUBLIC_DIR = path.join(APP_ROOT, "public");
const DB_DIR = path.join(APP_ROOT, "data");
const DB_FILE = path.join(DB_DIR, "cssstudio.sqlite3");

if (!fs.existsSync(DB_DIR)) fs.mkdirSync(DB_DIR, { recursive: true });

const PORT = process.env.PORT ? Number(process.env.PORT) : 3000;
const BASE_URL = process.env.CSS_BASE_URL || "";
const SESSION_SECRET = process.env.CSS_SESSION_SECRET || "change-me";

// -------- defaults --------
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
    discSize: 280,
    aura: 18,
    breathSeconds: 2.6,
    swirl: 0.18,
    drift: 0.12,
    bgPreset: "green_mystic"
  },
  autoplay: {
    enabled: false,
    trigger: "home",        // home | works | both
    playlistId: "liked",    // liked | uploads | custom:<id>
    volume: 0.35            // 0..1
  },
  customDomain: {
    enabled: false,
    domain: "",
    dnsTxtToken: "",
    verifiedAt: 0
  }
};

function deepMerge(dst, src) {
  if (!src || typeof src !== "object") return dst;
  for (const k of Object.keys(src)) {
    const v = src[k];
    if (v && typeof v === "object" && !Array.isArray(v)) {
      if (!dst[k] || typeof dst[k] !== "object") dst[k] = {};
      deepMerge(dst[k], v);
    } else {
      dst[k] = v;
    }
  }
  return dst;
}

function safeJsonParse(s) {
  try { return JSON.parse(s); } catch { return null; }
}

function clamp(n, a, b) {
  const x = Number(n);
  if (!Number.isFinite(x)) return a;
  return Math.max(a, Math.min(b, x));
}

// -------- db --------
const db = new Database(DB_FILE);
db.pragma("journal_mode = WAL");

db.exec(`
CREATE TABLE IF NOT EXISTS users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  provider TEXT NOT NULL,
  provider_id TEXT NOT NULL,
  name TEXT NOT NULL DEFAULT '',
  email TEXT NOT NULL DEFAULT '',
  avatar TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_users_provider ON users(provider, provider_id);

CREATE TABLE IF NOT EXISTS user_settings (
  user_id INTEGER PRIMARY KEY,
  settings_json TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- Light-shop reserved tables (MVP later)
CREATE TABLE IF NOT EXISTS products (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_user_id INTEGER NOT NULL,
  type TEXT NOT NULL DEFAULT 'digital',
  title TEXT NOT NULL,
  slug TEXT NOT NULL,
  description TEXT NOT NULL DEFAULT '',
  cover_url TEXT NOT NULL DEFAULT '',
  price_cents INTEGER NOT NULL DEFAULT 0,
  currency TEXT NOT NULL DEFAULT 'USD',
  visibility TEXT NOT NULL DEFAULT 'public',
  status TEXT NOT NULL DEFAULT 'draft',
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  FOREIGN KEY(owner_user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_products_slug ON products(slug);

CREATE TABLE IF NOT EXISTS feedback (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id INTEGER,
  type TEXT NOT NULL DEFAULT 'general',
  content TEXT NOT NULL,
  email TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT 'new',
  created_at INTEGER NOT NULL,
  FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE SET NULL
);
`);

const qGetUser = db.prepare("SELECT * FROM users WHERE provider=? AND provider_id=?");
const qInsUser = db.prepare("INSERT INTO users(provider, provider_id, name, email, avatar, created_at) VALUES(?,?,?,?,?,?)");
const qUpdUser = db.prepare("UPDATE users SET name=?, email=?, avatar=? WHERE id=?");

const qGetSettings = db.prepare("SELECT settings_json FROM user_settings WHERE user_id=?");
const qUpsertSettings = db.prepare(`
INSERT INTO user_settings(user_id, settings_json, updated_at)
VALUES(?,?,?)
ON CONFLICT(user_id) DO UPDATE SET settings_json=excluded.settings_json, updated_at=excluded.updated_at
`);

// -------- cookie helpers --------
function parseCookies(req) {
  const header = req.headers.cookie || "";
  const out = {};
  header.split(/;\s*/).filter(Boolean).forEach(kv => {
    const i = kv.indexOf("=");
    const k = decodeURIComponent(i >= 0 ? kv.slice(0, i) : kv);
    const v = decodeURIComponent(i >= 0 ? kv.slice(i + 1) : "");
    out[k] = v;
  });
  return out;
}

function isHttps(req) {
  const xf = String(req.headers["x-forwarded-proto"] || "").split(",")[0].trim().toLowerCase();
  if (xf === "https") return true;
  if (xf === "http") return false;
  return String(req.protocol || "http").toLowerCase() === "https";
}

function baseUrl(req) {
  const host = String((req.headers["x-forwarded-host"] || req.headers.host || "")).split(",")[0].trim();
  if (!host) return BASE_URL || "http://127.0.0.1:" + PORT;
  const h = host.toLowerCase();
  if (h.includes("127.0.0.1") || h.includes("localhost")) return "http://" + host;
  return "https://" + host;
}

function setCookie(res, name, value, opts = {}) {
  const parts = [encodeURIComponent(name) + "=" + encodeURIComponent(value)];
  if (opts.maxAge != null) parts.push("Max-Age=" + String(opts.maxAge));
  if (opts.httpOnly) parts.push("HttpOnly");
  if (opts.secure) parts.push("Secure");
  if (opts.sameSite) parts.push("SameSite=" + opts.sameSite);
  parts.push("Path=" + (opts.path || "/"));
  res.append("Set-Cookie", parts.join("; "));
}

function clearCookie(res, name, req) {
  setCookie(res, name, "", { httpOnly: true, secure: isHttps(req), sameSite: "Lax", maxAge: 0, path: "/" });
}

function hmac(data) {
  return crypto.createHmac("sha256", SESSION_SECRET).update(data).digest("hex");
}

// session cookie format: base64(json) + "." + hmac(base64)
function readSession(req) {
  const c = parseCookies(req);
  const raw = c.css_session || "";
  const dot = raw.lastIndexOf(".");
  if (dot <= 0) return null;
  const b64 = raw.slice(0, dot);
  const sig = raw.slice(dot + 1);
  if (!b64 || !sig) return null;
  if (hmac(b64) !== sig) return null;
  const json = safeJsonParse(Buffer.from(b64, "base64").toString("utf8"));
  if (!json || typeof json !== "object") return null;
  return json;
}

function writeSession(res, req, obj) {
  const b64 = Buffer.from(JSON.stringify(obj)).toString("base64");
  const sig = hmac(b64);
  setCookie(res, "css_session", `${b64}.${sig}`, {
    httpOnly: true,
    secure: isHttps(req),
    sameSite: "Lax",
    maxAge: 60 * 60 * 24 * 14, // 14d
    path: "/"
  });
}

function requireLogin(req, res) {
  const s = readSession(req);
  if (!s || !s.user || !s.user.id) {
    res.status(401).json({ ok: false, error: "login_required" });
    return null;
  }
  return s;
}

// -------- outbound https json --------
function httpsRequestJson(method, urlStr, headers, bodyStr) {
  return new Promise((resolve, reject) => {
    const u = new URL(urlStr);
    const opts = {
      method,
      hostname: u.hostname,
      path: u.pathname + (u.search || ""),
      headers: headers || {}
    };
    const req = https.request(opts, (resp) => {
      let data = "";
      resp.on("data", (d) => { data += d; });
      resp.on("end", () => {
        let json = null;
        try { json = JSON.parse(data); } catch {}
        resolve({ status: resp.statusCode || 0, headers: resp.headers || {}, text: data, json });
      });
    });
    req.on("error", reject);
    if (bodyStr) req.write(bodyStr);
    req.end();
  });
}

// -------- wechat mode --------
function wechatMode() {
  // qrconnect (开放平台网站应用扫码登录) is the one you want
  // reserved: mp (公众号网页授权) / mini (小程序)
  const m = String(process.env.CSS_WECHAT_MODE || "qrconnect").trim().toLowerCase();
  if (m === "qrconnect" || m === "website") return "qrconnect";
  if (m === "mp" || m === "snsapi_base" || m === "snsapi_userinfo") return "mp";
  return "qrconnect";
}

// -------- app --------
const app = express();
app.set("trust proxy", true);
app.use(express.json({ limit: "512kb" }));

// ---- health ----
app.get("/api/health", (req, res) => {
  res.json({
    ok: true,
    ts: Date.now(),
    node: process.version,
    port: PORT,
    db: { ok: true, file: DB_FILE },
    wechat: {
      mode: wechatMode(),
      hasId: !!process.env.CSS_WECHAT_CLIENT_ID,
      hasSecret: !!process.env.CSS_WECHAT_CLIENT_SECRET
    }
  });
});

// ---- me ----
function getUserSettingsOrDefault(userId) {
  const row = qGetSettings.get(userId);
  if (!row || !row.settings_json) return JSON.parse(JSON.stringify(DEFAULT_SETTINGS));
  const parsed = safeJsonParse(row.settings_json);
  if (!parsed || typeof parsed !== "object") return JSON.parse(JSON.stringify(DEFAULT_SETTINGS));
  const merged = JSON.parse(JSON.stringify(DEFAULT_SETTINGS));
  deepMerge(merged, parsed);
  // sanitize autoplay
  if (!merged.autoplay) merged.autoplay = JSON.parse(JSON.stringify(DEFAULT_SETTINGS.autoplay));
  merged.autoplay.enabled = !!merged.autoplay.enabled;
  merged.autoplay.trigger = ["home", "works", "both"].includes(merged.autoplay.trigger) ? merged.autoplay.trigger : "home";
  merged.autoplay.playlistId = String(merged.autoplay.playlistId || "liked");
  merged.autoplay.volume = clamp(merged.autoplay.volume, 0, 1);
  return merged;
}

app.get("/api/me", (req, res) => {
  const s = readSession(req);
  const loggedIn = !!(s && s.user && s.user.id);
  let settings = JSON.parse(JSON.stringify(DEFAULT_SETTINGS));

  if (loggedIn) {
    settings = getUserSettingsOrDefault(Number(s.user.id));
  } else {
    // anonymous fallback: allow reading anon settings cookie if exists
    const c = parseCookies(req);
    if (c.css_anon_settings) {
      const parsed = safeJsonParse(Buffer.from(String(c.css_anon_settings), "base64").toString("utf8"));
      if (parsed && typeof parsed === "object") {
        settings = JSON.parse(JSON.stringify(DEFAULT_SETTINGS));
        deepMerge(settings, parsed);
      }
    }
  }

  res.json({
    ok: true,
    loggedIn,
    user: loggedIn ? s.user : null,
    settings
  });
});

// ---- write settings (DB for logged in; cookie for anon) ----
app.post("/api/me/settings", (req, res) => {
  const s = readSession(req);
  const patch = req.body || {};

  // sanitize only what we accept
  const next = JSON.parse(JSON.stringify(DEFAULT_SETTINGS));
  if (s && s.user && s.user.id) {
    const current = getUserSettingsOrDefault(Number(s.user.id));
    deepMerge(next, current);
  }

  deepMerge(next, patch);

  // hard sanitize autoplay
  if (!next.autoplay) next.autoplay = JSON.parse(JSON.stringify(DEFAULT_SETTINGS.autoplay));
  next.autoplay.enabled = !!next.autoplay.enabled;
  next.autoplay.trigger = ["home", "works", "both"].includes(next.autoplay.trigger) ? next.autoplay.trigger : "home";
  next.autoplay.playlistId = String(next.autoplay.playlistId || "liked").slice(0, 120);
  next.autoplay.volume = clamp(next.autoplay.volume, 0, 1);

  // sanitize language
  next.uiLanguage = String(next.uiLanguage || "en").slice(0, 16);

  // persist
  if (s && s.user && s.user.id) {
    qUpsertSettings.run(Number(s.user.id), JSON.stringify(next), Date.now());
    return res.json({ ok: true, settings: next });
  }

  // anon fallback cookie
  const b64 = Buffer.from(JSON.stringify(next)).toString("base64");
  setCookie(res, "css_anon_settings", b64, {
    httpOnly: false,
    secure: isHttps(req),
    sameSite: "Lax",
    maxAge: 60 * 60 * 24 * 30,
    path: "/"
  });
  res.json({ ok: true, settings: next });
});

// ---- logout ----
app.post("/api/logout", (req, res) => {
  clearCookie(res, "css_session", req);
  res.json({ ok: true });
});
app.get("/api/logout", (req, res) => {
  clearCookie(res, "css_session", req);
  res.json({ ok: true });
});

// ---- debug (no secrets) ----
app.get("/api/debug/wechat_env", (req, res) => {
  res.json({
    ok: true,
    mode: wechatMode(),
    clientId: process.env.CSS_WECHAT_CLIENT_ID ? (String(process.env.CSS_WECHAT_CLIENT_ID).slice(0, 6) + "…") : "",
    baseUrl: baseUrl(req),
    callback: baseUrl(req) + "/oauth/wechat/callback"
  });
});

// ---- OAuth: WeChat (qrconnect) ----
function setStateCookie(res, req, name, state) {
  setCookie(res, name, state, { httpOnly: true, secure: isHttps(req), sameSite: "Lax", maxAge: 300, path: "/" });
}

app.get("/oauth/wechat/start", (req, res) => {
  const appid = String(process.env.CSS_WECHAT_CLIENT_ID || "").trim();
  if (!appid) return res.status(500).send("Missing CSS_WECHAT_CLIENT_ID");

  const state = crypto.randomBytes(16).toString("hex");
  setStateCookie(res, req, "css_wc_state", state);

  const redirectUri = baseUrl(req) + "/oauth/wechat/callback";

  // mode=qrconnect: open platform website app
  const url =
    "https://open.weixin.qq.com/connect/qrconnect" +
    "?appid=" + encodeURIComponent(appid) +
    "&redirect_uri=" + encodeURIComponent(redirectUri) +
    "&response_type=code" +
    "&scope=" + encodeURIComponent("snsapi_login") +
    "&state=" + encodeURIComponent(state) +
    "#wechat_redirect";

  res.redirect(url);
});

app.get("/oauth/wechat/callback", async (req, res) => {
  const appid = String(process.env.CSS_WECHAT_CLIENT_ID || "").trim();
  const secret = String(process.env.CSS_WECHAT_CLIENT_SECRET || "").trim();
  if (!appid || !secret) return res.status(500).send("Missing WeChat env");

  const code = String(req.query.code || "");
  const state = String(req.query.state || "");
  if (!code) return res.status(400).send("Missing code");

  const cookies = parseCookies(req);
  if (!cookies.css_wc_state || cookies.css_wc_state !== state) {
    return res.status(400).send("Bad state");
  }

  // Step1: token
  const tokenUrl =
    "https://api.weixin.qq.com/sns/oauth2/access_token" +
    "?appid=" + encodeURIComponent(appid) +
    "&secret=" + encodeURIComponent(secret) +
    "&code=" + encodeURIComponent(code) +
    "&grant_type=authorization_code";

  const tokenResp = await httpsRequestJson("GET", tokenUrl);
  const tk = tokenResp.json || {};
  if (!tk.access_token || !tk.openid) {
    return res.status(502).send("WeChat token error: " + tokenResp.text);
  }

  // Step2: userinfo
  const userUrl =
    "https://api.weixin.qq.com/sns/userinfo" +
    "?access_token=" + encodeURIComponent(tk.access_token) +
    "&openid=" + encodeURIComponent(tk.openid) +
    "&lang=en";

  const meResp = await httpsRequestJson("GET", userUrl);
  const me = meResp.json || {};
  if (!me.openid || me.errcode) {
    return res.status(502).send("WeChat userinfo error: " + meResp.text);
  }

  // upsert user
  const provider = "wechat";
  const providerId = String(me.openid);
  const name = String(me.nickname || "WeChat User");
  const avatar = String(me.headimgurl || "");
  const email = "";

  let row = qGetUser.get(provider, providerId);
  if (!row) {
    const info = qInsUser.run(provider, providerId, name, email, avatar, Date.now());
    row = { id: info.lastInsertRowid, provider, provider_id: providerId, name, email, avatar };
  } else {
    qUpdUser.run(name, email, avatar, row.id);
  }

  // ensure settings exist
  const currentSettings = getUserSettingsOrDefault(Number(row.id));
  qUpsertSettings.run(Number(row.id), JSON.stringify(currentSettings), Date.now());

  // session
  writeSession(res, req, {
    user: { id: Number(row.id), provider, name, email, picture: avatar },
    issuedAt: Date.now()
  });

  clearCookie(res, "css_wc_state", req);
  res.redirect("/app");
});

// ---- feedback (light) ----
app.post("/api/feedback", (req, res) => {
  const s = readSession(req);
  const userId = s && s.user && s.user.id ? Number(s.user.id) : null;
  const type = String(req.body?.type || "general").slice(0, 32);
  const content = String(req.body?.content || "").trim();
  const email = String(req.body?.email || "").trim().slice(0, 120);
  if (!content) return res.status(400).json({ ok: false, error: "missing_content" });

  const ins = db.prepare("INSERT INTO feedback(user_id,type,content,email,status,created_at) VALUES(?,?,?,?,?,?)");
  ins.run(userId, type, content, email, "new", Date.now());
  res.json({ ok: true });
});

// ---- app shell ----
app.get("/app", (req, res) => {
  const html = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width, initial-scale=1"/>
  <title>CSS Studio</title>
  <link rel="stylesheet" href="/styles.css"/>
</head>
<body>
  <div id="app">
    <div id="stage"></div>
    <div id="hud"></div>
  </div>
  <script src="/ui.js" defer></script>
  <script src="/app.js" defer></script>
</body>
</html>`;
  res.set("Content-Type", "text/html; charset=utf-8");
  res.send(html);
});

// ---- static ----
app.use(express.static(PUBLIC_DIR, { maxAge: "1h", etag: true }));

// home: keep your existing UI index if present, else redirect to /app
app.get("/", (req, res) => {
  const idx = path.join(PUBLIC_DIR, "index.html");
  if (fs.existsSync(idx)) return res.sendFile(idx);
  res.redirect("/app");
});

app.use((err, req, res, next) => {
  const code = err?.status || 500;
  res.status(code).send(String(err?.stack || err?.message || err));
});

app.listen(PORT, "127.0.0.1", () => {
  console.log(`[cssstudio] listening on http://127.0.0.1:${PORT}`);
  console.log(`[cssstudio] public: ${PUBLIC_DIR}`);
  console.log(`[cssstudio] db: ${DB_FILE}`);
});
