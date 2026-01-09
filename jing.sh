#!/usr/bin/env bash
set -euo pipefail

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

need_cmd(){ command -v "$1" >/dev/null 2>&1 || { ERR "Missing command: $1"; return 1; }; }
safe_mkdir(){ mkdir -p "$1"; chmod 755 "$1" 2>/dev/null || true; }

stop_service(){
  LOG "Stopping via cssstudio-stop / systemd ..."
  if command -v cssstudio-stop >/dev/null 2>&1; then cssstudio-stop || true; fi
  if systemctl list-unit-files | grep -qE '^cssstudio\.service'; then sudo systemctl stop cssstudio >/dev/null 2>&1 || true; fi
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
  LOG "Starting cssstudio ..."
  sudo systemctl daemon-reload
  sudo systemctl enable cssstudio >/dev/null 2>&1 || true
  sudo systemctl restart cssstudio
}

write_helpers(){
  LOG "Writing helper commands ..."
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
  LOG "Ensuring env file at ${ENV_FILE} (append-only defaults) ..."
  sudo mkdir -p "$ENV_DIR"
  sudo touch "$ENV_FILE"
  sudo chmod 600 "$ENV_FILE" || true
  add_kv(){ local k="$1" v="$2"; if ! sudo grep -qE "^${k}=" "$ENV_FILE"; then echo "${k}=${v}" | sudo tee -a "$ENV_FILE" >/dev/null; fi; }
  add_kv "PORT" "${PORT}"
  add_kv "CSS_DOMAIN" "${DOMAIN}"
  add_kv "CSS_BASE_URL" "https://${DOMAIN}"
  add_kv "CSS_SESSION_SECRET" "change-me-please"
}

write_package_json(){
  LOG "Writing ${WEB}/package.json ..."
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
  LOG "npm install ..."
  need_cmd node || { ERR "node missing"; exit 1; }
  need_cmd npm || { ERR "npm missing"; exit 1; }
  (cd "$WEB" && npm install --omit=dev --no-audit --no-fund) || { ERR "npm install failed"; exit 1; }
}

write_server(){
  LOG "Writing ${WEB}/server.cjs (FIX: /public static fallback + debug) ..."
  cat > "${WEB}/server.cjs" <<'JS'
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

const WEB_DIR = __dirname;
const PUBLIC_DIR = path.resolve(WEB_DIR, 'public');   // FIX: resolve strictly
const DATA_DIR = path.resolve(WEB_DIR, 'data');
const DB_PATH = path.join(DATA_DIR, 'cssstudio.sqlite');

fs.mkdirSync(DATA_DIR, { recursive: true });

const db = new sqlite3.Database(DB_PATH);
db.serialize(() => {
  db.run(`PRAGMA journal_mode=WAL;`);
  db.run(`CREATE TABLE IF NOT EXISTS sessions(token TEXT PRIMARY KEY,user_id TEXT,created_at INTEGER,expires_at INTEGER);`);
  db.run(`CREATE TABLE IF NOT EXISTS users(id TEXT PRIMARY KEY,email TEXT,name TEXT,avatar TEXT,provider TEXT,provider_id TEXT,created_at INTEGER,updated_at INTEGER);`);
});

function now(){ return Date.now(); }
function uid(){ return crypto.randomBytes(16).toString('hex'); }

const app = express();
app.disable('x-powered-by');
app.use(cookieParser());
app.use(express.json({ limit:'1mb' }));
app.use(express.urlencoded({ extended:true }));

// FIX: make /public always work even if nginx fails
app.use('/public', express.static(PUBLIC_DIR, { maxAge:'1h', etag:true, fallthrough:true }));

// Debug where static is
app.get('/api/debug/public', (req,res)=>{
  const p1 = path.join(PUBLIC_DIR,'styles.css');
  const p2 = path.join(PUBLIC_DIR,'app.js');
  res.json({
    ok:true,
    PUBLIC_DIR,
    styles_exists: fs.existsSync(p1),
    appjs_exists: fs.existsSync(p2),
    styles_size: fs.existsSync(p1)? fs.statSync(p1).size : 0,
    appjs_size: fs.existsSync(p2)? fs.statSync(p2).size : 0
  });
});

app.get('/api/health', (req,res)=>res.json({ ok:true, ts:new Date().toISOString() }));

app.get('/', (req,res)=>res.sendFile(path.join(PUBLIC_DIR,'index.html')));
app.get('/app', (req,res)=>res.redirect(301,'/app/'));
app.get('/app/', (req,res)=>res.sendFile(path.join(PUBLIC_DIR,'app.html')));

// explicit fallbacks for common assets
app.get('/favicon.ico', (req,res)=>res.status(404).end());

app.listen(PORT, LISTEN_ADDR, ()=>console.log(`[cssstudio] listening on http://${LISTEN_ADDR}:${PORT} public=${PUBLIC_DIR}`));
JS
}

write_public(){
  LOG "Writing public files ..."
  safe_mkdir "$PUB"
  cat > "${PUB}/index.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"/><meta name="viewport" content="width=device-width,initial-scale=1"/>
<title>CSS Studio</title><link rel="stylesheet" href="/public/styles.css"/></head>
<body><div style="padding:32px;font-family:system-ui;color:#e9fff1;background:#050708;min-height:100vh">
<h1>CSS Studio</h1>
<p><a href="/app/">Enter App</a></p>
</div></body></html>
HTML
  cat > "${PUB}/app.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"/><meta name="viewport" content="width=device-width,initial-scale=1"/>
<title>CSS Studio / App</title><link rel="stylesheet" href="/public/styles.css"/></head>
<body><div id="app" style="padding:18px;font-family:system-ui;color:#e9fff1"></div>
<script src="/public/app.js"></script></body></html>
HTML
  cat > "${PUB}/styles.css" <<'CSS'
body{margin:0;background:#050708;color:#e9fff1}
a{color:#00ff3a}
CSS
  cat > "${PUB}/app.js" <<'JS'
(async function(){
  const r = await fetch('/api/health'); const j = await r.json();
  document.getElementById('app').textContent = 'App OK: ' + JSON.stringify(j);
})();
JS
}

write_systemd(){
  LOG "Writing systemd unit ..."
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

  sudo mkdir -p /etc/systemd/system/cssstudio.service.d
  sudo tee /etc/systemd/system/cssstudio.service.d/10-clean-port.conf >/dev/null <<UNIT
[Service]
ExecStartPre=/bin/sh -lc 'pids="\$(/usr/sbin/ss -lptn "sport = :${PORT}" 2>/dev/null | sed -n "s/.*pid=\([0-9]\+\).*/\1/p" | sort -u)"; if [ -n "\$pids" ]; then echo "[cssstudio] killing pids on :${PORT} => \$pids"; kill -TERM \$pids 2>/dev/null || true; sleep 1; kill -KILL \$pids 2>/dev/null || true; fi'
UNIT
}

write_nginx(){
  LOG "Configuring nginx with /public alias + proxy ..."
  need_cmd nginx || { ERR "nginx missing"; exit 1; }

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

  location = / { proxy_pass http://${LISTEN_ADDR}:${PORT}; }
  location ^~ /app/ { proxy_pass http://${LISTEN_ADDR}:${PORT}; }
  location ^~ /api/ { proxy_pass http://${LISTEN_ADDR}:${PORT}; }
  location / {
    proxy_pass http://${LISTEN_ADDR}:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
  }
}
NG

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

  location / {
    proxy_pass http://${LISTEN_ADDR}:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
  }
}
NG
  fi

  sudo ln -sf "$NG_AVAILABLE" "$NG_ENABLED"

  # disable any other enabled site claiming cssstudio.app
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

smoke(){
  LOG "Smoke test (should be 200) ..."
  curl -sS -I "http://${LISTEN_ADDR}:${PORT}/api/health" | sed -n '1,8p' || true
  curl -sS -I "http://${LISTEN_ADDR}:${PORT}/public/styles.css" | sed -n '1,8p' || true
  curl -sS -I "https://${DOMAIN}/api/health" | sed -n '1,8p' || true
  curl -sS -I "https://${DOMAIN}/public/styles.css" | sed -n '1,8p' || true
  curl -sS "https://${DOMAIN}/api/debug/public" || true
  echo
}

main(){
  stop_service
  safe_mkdir "$ROOT"; safe_mkdir "$WEB"; safe_mkdir "$PUB"; safe_mkdir "$DATA"
  write_helpers
  write_env
  write_package_json
  npm_install
  write_server
  write_public
  write_systemd
  write_nginx
  sudo chown -R www-data:www-data "$ROOT" || true
  sudo chmod -R a+rX "$ROOT" || true
  start_service
  smoke
  LOG "DONE."
}

main "$@"