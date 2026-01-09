#!/usr/bin/env bash
# CSS Studio one-key deploy script (v1.2.3)
# Goals:
# - Fix deploy-time bash syntax errors (safe heredocs, no accidental command substitution)
# - Fix systemd ExecStartPre permission issues (run prestart as root with "+" + PermissionsStartOnly)
# - Harden /etc/cssstudio/cssstudio.env (sanitize invalid lines; prevent "gmail.com,: command not found")
# - Ship iOS2026 glass+green orb logo (true circle; stronger highlights/rim/refraction)
# - Fix UI: lang/login pinned top-left/top-right; lang shows 10 + More/Less; mic prompt once; mic->login flow
# - Fix dropdown behavior: selecting panel hides dropdown and shows target panel; dropdown never covers panels

set -euo pipefail

APP_NAME="cssstudio"
DOMAIN="cssstudio.app"
WWW_DOMAIN="www.cssstudio.app"

REPO_DIR="/var/www/cssstudio"
WEB_DIR="${REPO_DIR}/web"
PUBLIC_DIR="${WEB_DIR}/public"
DATA_DIR="${WEB_DIR}/data"

ENV_DIR="/etc/cssstudio"
ENV_FILE="${ENV_DIR}/cssstudio.env"

SYSTEMD_UNIT="/etc/systemd/system/${APP_NAME}.service"
PRESTART="/usr/local/bin/${APP_NAME}-prestart"

NODE_BIN="/usr/bin/node"
PORT_DEFAULT="3000"
HOST_DEFAULT="127.0.0.1"

log(){ echo "[cssstudio_script] $*"; }
fatal(){ echo "[cssstudio_script][FATAL] $*" >&2; exit 1; }

need_root(){
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    fatal "Please run as root: sudo bash $0 deploy"
  fi
}

usage(){
  cat <<'EOF'
Usage: sudo bash cssstudio.sh deploy
EOF
}

cmd_exists(){ command -v "$1" >/dev/null 2>&1; }

ensure_tools(){
  for t in nginx systemctl ss curl sed awk grep; do
    cmd_exists "$t" || fatal "Missing required tool: $t"
  done
  cmd_exists node || fatal "node not found"
  cmd_exists npm  || fatal "npm not found"
}

backup_if_exists(){
  local path="$1"
  if [ -e "$path" ] || [ -L "$path" ]; then
    local ts
    ts="$(date +%Y%m%d-%H%M%S)"
    cp -a "$path" "${path}.bak.${ts}" 2>/dev/null || true
  fi
}

kill_port(){
  local port="$1"
  local pids=""
  pids="$(ss -lptn "sport = :${port}" 2>/dev/null | sed -n 's/.*pid=\([0-9]\+\).*/\1/p' | sort -u | tr '\n' ' ' || true)"
  if [ -n "${pids// }" ]; then
    log "Killing pids on :${port} => ${pids}"
    kill -TERM $pids 2>/dev/null || true
    sleep 1
    kill -KILL $pids 2>/dev/null || true
  fi
}

ensure_dirs(){
  mkdir -p "$REPO_DIR" "$WEB_DIR" "$PUBLIC_DIR" "$DATA_DIR" "$ENV_DIR"
  chown -R www-data:www-data "$WEB_DIR" || true
}

# Safe file writer (NO argument interpolation; content must be piped via heredoc)
write_file_stdin(){
  local path="$1"
  mkdir -p "$(dirname "$path")"
  cat > "$path"
}

# -------- v1.2.3: env hardening (sanitize + permissions) ----------
# Why: your env accidentally contains non KEY=VALUE lines (e.g. "jingdujing@gmail.com,")
# which breaks `source` and prevents service from starting.
sanitize_env(){
  local tmp
  tmp="$(mktemp)"
  if [ -f "$ENV_FILE" ]; then
    # keep only:
    # - blank lines
    # - comments
    # - strict KEY=VALUE (KEY: [A-Za-z_][A-Za-z0-9_]*)
    awk '
      /^[[:space:]]*$/ { print; next }
      /^[[:space:]]*#/ { print; next }
      /^[A-Za-z_][A-Za-z0-9_]*=/ { print; next }
      { print "# [sanitized] " $0 }
    ' "$ENV_FILE" > "$tmp"
  else
    : > "$tmp"
  fi

  # Ensure required keys exist (append if missing)
  grep -q '^CSS_BASE_URL=' "$tmp" || echo "CSS_BASE_URL=https://${DOMAIN}" >> "$tmp"
  grep -q '^CSS_SESSION_SECRET=' "$tmp" || echo "CSS_SESSION_SECRET=change-me-please" >> "$tmp"
  grep -q '^PORT=' "$tmp" || echo "PORT=${PORT_DEFAULT}" >> "$tmp"
  grep -q '^HOST=' "$tmp" || echo "HOST=${HOST_DEFAULT}" >> "$tmp"

  backup_if_exists "$ENV_FILE"
  umask 077
  cat "$tmp" > "$ENV_FILE"
  rm -f "$tmp"

  chmod 640 "$ENV_FILE" || true
  chown root:www-data "$ENV_FILE" || true
}

heal_env_file(){
  mkdir -p "$ENV_DIR"

  if [ -d "$ENV_FILE" ]; then
    log "ENV path is a DIRECTORY (invalid). Backing up and recreating file."
    backup_if_exists "$ENV_FILE"
    rm -rf "$ENV_FILE"
  fi
  if [ -L "$ENV_FILE" ] && [ ! -e "$ENV_FILE" ]; then
    log "ENV path is a BROKEN symlink. Backing up and recreating file."
    backup_if_exists "$ENV_FILE"
    rm -f "$ENV_FILE"
  fi
  if [ ! -f "$ENV_FILE" ]; then
    log "Creating env file: $ENV_FILE"
    umask 077
    cat > "$ENV_FILE" <<EOF
CSS_BASE_URL=https://${DOMAIN}
CSS_SESSION_SECRET=change-me-please
PORT=${PORT_DEFAULT}
HOST=${HOST_DEFAULT}
# Optional:
# OPENAI_API_KEY=sk-...
# OPENAI_IMAGE_MODEL=gpt-image-1
EOF
  else
    log "Env exists: $ENV_FILE (kept)"
  fi

  sanitize_env
}

write_prestart(){
  log "Writing prestart helper: $PRESTART"
  backup_if_exists "$PRESTART"
  cat > "$PRESTART" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "[cssstudio-prestart] env sanity:"

ENV_DIR="/etc/cssstudio"
ENV_FILE="${ENV_DIR}/cssstudio.env"

# Prestart must NOT try to create env when running as non-root.
# We only verify readability and basic shape; deploy script heals it as root.
if [ ! -f "$ENV_FILE" ]; then
  echo "[cssstudio-prestart][FATAL] missing $ENV_FILE (run deploy again as root)"
  exit 1
fi

if [ ! -r "$ENV_FILE" ]; then
  echo "[cssstudio-prestart][FATAL] not readable: $ENV_FILE"
  ls -la "$ENV_FILE" || true
  exit 1
fi

# shellcheck disable=SC1090
set -a
# If env contains invalid lines, "source" will fail; deploy sanitizes.
source "$ENV_FILE"
set +a

: "${PORT:=3000}"
: "${HOST:=127.0.0.1}"

pids="$(/usr/sbin/ss -lptn "sport = :${PORT}" 2>/dev/null | sed -n 's/.*pid=\([0-9]\+\).*/\1/p' | sort -u | tr '\n' ' ' || true)"
if [ -n "${pids// }" ]; then
  echo "[cssstudio-prestart] killing pids on :${PORT} => $pids"
  kill -TERM $pids 2>/dev/null || true
  sleep 1
  kill -KILL $pids 2>/dev/null || true
fi
exit 0
EOF
  chmod +x "$PRESTART"
}

write_systemd(){
  log "Writing systemd service: $SYSTEMD_UNIT"
  backup_if_exists "$SYSTEMD_UNIT"

  # IMPORTANT:
  # - Service runs as www-data
  # - ExecStartPre needs root to kill stray port pids reliably, so we use:
  #   PermissionsStartOnly=true and ExecStartPre=+<cmd> (run as root)
  cat > "$SYSTEMD_UNIT" <<EOF
[Unit]
Description=CSS Studio (${DOMAIN})
After=network.target
StartLimitIntervalSec=0
StartLimitBurst=0

[Service]
Type=simple
User=www-data
Group=www-data
WorkingDirectory=${WEB_DIR}
EnvironmentFile=${ENV_FILE}

PermissionsStartOnly=true
ExecStartPre=+${PRESTART}

ExecStart=${NODE_BIN} ${WEB_DIR}/server.cjs
Restart=always
RestartSec=2
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "${APP_NAME}" >/dev/null 2>&1 || true
}

write_nginx_site(){
  log "Writing nginx site: /etc/nginx/sites-available/${DOMAIN}"
  local NGINX_SITE="/etc/nginx/sites-available/${DOMAIN}"
  local NGINX_SITE_LINK="/etc/nginx/sites-enabled/${DOMAIN}"
  backup_if_exists "$NGINX_SITE"

  cat > "$NGINX_SITE" <<EOF
map \$http_upgrade \$connection_upgrade { default upgrade; '' close; }

server {
  listen 80;
  server_name ${DOMAIN} ${WWW_DOMAIN};
  if (-f /etc/letsencrypt/live/${DOMAIN}/fullchain.pem) { return 301 https://\$host\$request_uri; }

  root ${PUBLIC_DIR};
  index index.html;

  location /public/ {
    alias ${PUBLIC_DIR}/;
    access_log off;
    add_header Cache-Control "public, max-age=3600";
    try_files \$uri =404;
  }

  location /api/ {
    proxy_pass http://${HOST_DEFAULT}:${PORT_DEFAULT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
  }

  location = / { try_files /index.html =404; }
  location ^~ /aop/ { try_files /index.html =404; }
  location / { try_files \$uri /index.html; }
}

server {
  listen 443 ssl http2;
  server_name ${DOMAIN} ${WWW_DOMAIN};

  ssl_certificate     /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;

  root ${PUBLIC_DIR};
  index index.html;

  location /public/ {
    alias ${PUBLIC_DIR}/;
    access_log off;
    add_header Cache-Control "public, max-age=3600";
    try_files \$uri =404;
  }

  location = /favicon.ico { try_files /favicon.ico =404; access_log off; }

  location /api/ {
    proxy_pass http://${HOST_DEFAULT}:${PORT_DEFAULT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
  }

  location = / { try_files /index.html =404; }
  location ^~ /aop/ { try_files /index.html =404; }
  location / { try_files \$uri /index.html; }
}
EOF

  rm -f "$NGINX_SITE_LINK" || true
  ln -sf "$NGINX_SITE" "$NGINX_SITE_LINK"
  nginx -t
  systemctl reload nginx || systemctl restart nginx
}

patch_index_html(){
  local idx="${PUBLIC_DIR}/index.html"
  [ -f "$idx" ] || fatal "Missing ${idx}"

  if ! grep -q "patch.runtime.css" "$idx"; then
    log "Patching index.html to load runtime patch css/js"
    backup_if_exists "$idx"
    sed -i 's#</head>#  <link rel="stylesheet" href="/public/patch.runtime.css"/>\n</head>#' "$idx"
    sed -i 's#</body>#  <script src="/public/patch.runtime.js"></script>\n</body>#' "$idx"
  else
    log "index.html already patched"
  fi
}

# --- server patch (minimal, additive; keeps your existing app) ---
patch_server_cjs(){
  local f="${WEB_DIR}/server.cjs"
  [ -f "$f" ] || fatal "Missing ${f}"

  if grep -q "CSSSTUDIO_PATCH_V1_2_3" "$f"; then
    log "server.cjs already patched v1.2.3"
    return
  fi

  log "Patching server.cjs (v1.2.3 additive patch)"
  backup_if_exists "$f"

  cat >> "$f" <<'EOF'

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
EOF
}

write_runtime_patch_css(){
  log "Writing runtime patch css (iOS2026 glass + green/black orb; true circle; strong highlight/rim)"
  local out="${PUBLIC_DIR}/patch.runtime.css"
  backup_if_exists "$out"

  cat > "$out" <<'EOF'
/* CSS Studio runtime patch CSS (v1.2.3) */

/* ---- top bar pinning ---- */
.header, .top, #topbar, .bar, .nav, .toolbar {
  position: fixed !important;
  top: 10px !important;
  left: 0;
  right: 0;
  z-index: 9999;
  pointer-events: none;
}
.header .left, .top .left, #topbar .left, .bar .left, .nav .left, .toolbar .left,
.header .right,.top .right,#topbar .right,.bar .right,.nav .right,.toolbar .right {
  pointer-events: auto;
}
.header .left, .top .left, #topbar .left, .bar .left, .nav .left, .toolbar .left { position: absolute; left: 16px; top: 0; }
.header .right,.top .right,#topbar .right,.bar .right,.nav .right,.toolbar .right { position: absolute; right: 16px; top: 0; }

/* ---- menus always attach under their buttons (never bottom) ---- */
.menu {
  position: absolute !important;
  top: calc(100% + 10px) !important;
  left: 0 !important;
  bottom: auto !important;
  max-height: min(70vh, 520px);
  overflow: auto;
  z-index: 10000;
}
.right .menu { right: 0 !important; left: auto !important; }

/* ---- iOS2026 glass cards ---- */
:root{
  --glass-bg: rgba(255,255,255,0.06);
  --glass-stroke: rgba(255,255,255,0.14);
  --glass-hi: rgba(255,255,255,0.22);
  --neo-green: #00ff66;
  --neo-green-soft: rgba(0,255,102,0.35);
  --neo-green-strong: rgba(0,255,102,0.62);
  --bg-deep: #030605;
}

/* default background polish */
html, body{
  background: radial-gradient(1200px 800px at 50% 35%, rgba(0,255,102,0.22), rgba(0,0,0,0) 65%),
              radial-gradient(1400px 1000px at 50% 50%, rgba(0,80,35,0.45), rgba(0,0,0,0) 70%),
              var(--bg-deep) !important;
}

/* ---- LOGO: true circular glass orb ---- */
#logo.logo{
  position: relative;
  display: grid;
  place-items: center;
  border-radius: 9999px;
  aspect-ratio: 1 / 1;
  overflow: hidden;

  /* size targets:
     - desktop: ~1/5 width
     - mobile:  ~1/3 width
  */
  width: min(22vw, 260px);
  height: auto;

  margin-inline: auto;

  background:
    radial-gradient(120% 120% at 30% 25%, rgba(255,255,255,0.22), rgba(255,255,255,0) 38%),
    radial-gradient(100% 100% at 55% 60%, rgba(0,255,102,0.24), rgba(0,0,0,0) 55%),
    radial-gradient(120% 120% at 50% 50%, rgba(0,0,0,0.86), rgba(0,0,0,0.95) 70%);

  box-shadow:
    0 0 0 1px rgba(255,255,255,0.08) inset,
    0 0 0 2px rgba(0,255,102,0.10) inset,
    0 18px 60px rgba(0,0,0,0.55),
    0 0 120px rgba(0,255,102,0.28);

  transform: translateZ(0);
}

/* glossy rim/refraction */
#logo.logo::before{
  content:"";
  position:absolute; inset: -2px;
  border-radius: 9999px;
  background:
    radial-gradient(120% 80% at 30% 22%, rgba(255,255,255,0.55), rgba(255,255,255,0) 40%),
    radial-gradient(90% 90% at 70% 70%, rgba(0,255,102,0.22), rgba(0,255,102,0) 55%),
    conic-gradient(from 90deg, rgba(0,255,102,0.0), rgba(0,255,102,0.35), rgba(255,255,255,0.18), rgba(0,255,102,0.0));
  opacity: 0.95;
  filter: blur(0.2px);
  pointer-events:none;
}

/* strong glass edge highlight */
#logo.logo::after{
  content:"";
  position:absolute; inset: 0;
  border-radius: 9999px;
  box-shadow:
    0 0 0 1px rgba(255,255,255,0.14) inset,
    0 0 0 2px rgba(0,255,102,0.14) inset,
    0 0 0 8px rgba(0,0,0,0.22) inset,
    0 0 40px rgba(0,255,102,0.32);
  pointer-events:none;
}

/* logo text */
#logo .logoText{
  font-weight: 800;
  letter-spacing: 0.06em;
  color: rgba(255,255,255,0.96);
  text-shadow: 0 0 18px rgba(0,255,102,0.35);
  font-size: clamp(44px, 5.4vw, 84px);
  line-height: 1;
  position: relative;
  z-index: 2;
}

#logo .logoSub{
  margin-top: 8px;
  font-size: clamp(11px, 1.2vw, 14px);
  letter-spacing: 0.55em;
  padding-left: 0.55em;
  color: rgba(255,255,255,0.72);
  position: relative;
  z-index: 2;
}

/* Mobile sizing: ~1/3 width */
@media (max-width: 760px){
  #logo.logo{
    width: min(34vw, 220px);
  }
}

/* ---- green aura pulse (idle) + stronger when "listening" ---- */
@keyframes cssAuraPulse {
  0%   { filter: drop-shadow(0 0 18px rgba(0,255,102,0.20)) drop-shadow(0 0 44px rgba(0,255,102,0.14)); }
  50%  { filter: drop-shadow(0 0 30px rgba(0,255,102,0.36)) drop-shadow(0 0 84px rgba(0,255,102,0.22)); }
  100% { filter: drop-shadow(0 0 18px rgba(0,255,102,0.20)) drop-shadow(0 0 44px rgba(0,255,102,0.14)); }
}
#logo.logo { animation: cssAuraPulse 2.6s ease-in-out infinite; }
#logo.logo.listening { animation-duration: 1.1s; }
#logo.logo.listening.strong { animation-duration: 0.65s; }

/* ---- mic modal: glass + real mic shape ---- */
#cssMicModal{
  position: fixed;
  inset: 0;
  display: none;
  z-index: 20000;
  background: rgba(0,0,0,0.55);
  backdrop-filter: blur(14px);
}
#cssMicModal.show{ display:block; }
#cssMicModal .card{
  width: min(520px, calc(100vw - 32px));
  margin: 18vh auto 0;
  padding: 18px 18px 16px;
  border-radius: 22px;
  background: var(--glass-bg);
  border: 1px solid var(--glass-stroke);
  box-shadow: 0 18px 80px rgba(0,0,0,0.65);
}
#cssMicModal .row{
  display:flex; gap:14px; align-items:center;
}
#cssMicModal .title{
  font-weight: 800;
  color: rgba(255,255,255,0.95);
  font-size: 16px;
  margin: 0;
}
#cssMicModal .desc{
  margin: 6px 0 0;
  color: rgba(255,255,255,0.74);
  line-height: 1.35;
  font-size: 13px;
}
#cssMicModal .actions{
  margin-top: 14px;
  display:flex; gap:10px; justify-content:flex-end; flex-wrap:wrap;
}
#cssMicModal button{
  border: 1px solid rgba(255,255,255,0.18);
  background: rgba(255,255,255,0.08);
  color: rgba(255,255,255,0.92);
  border-radius: 999px;
  padding: 9px 12px;
}
#cssMicModal button.primary{
  border-color: rgba(0,255,102,0.35);
  background: rgba(0,255,102,0.16);
  box-shadow: 0 0 26px rgba(0,255,102,0.14);
}
#cssMicIcon{
  width: 64px;
  height: 64px;
  border-radius: 18px;
  background:
    radial-gradient(120% 120% at 30% 25%, rgba(255,255,255,0.35), rgba(255,255,255,0) 45%),
    radial-gradient(120% 120% at 60% 70%, rgba(0,255,102,0.18), rgba(0,0,0,0) 55%),
    rgba(255,255,255,0.06);
  border: 1px solid rgba(255,255,255,0.14);
  position: relative;
  box-shadow:
    0 0 0 1px rgba(0,255,102,0.10) inset,
    0 0 44px rgba(0,255,102,0.22);
  overflow:hidden;
}
/* mic body */
#cssMicIcon::before{
  content:"";
  position:absolute;
  left: 50%;
  top: 14px;
  width: 20px;
  height: 28px;
  transform: translateX(-50%);
  border-radius: 10px;
  background: linear-gradient(180deg, rgba(255,255,255,0.80), rgba(255,255,255,0.20));
  box-shadow: 0 0 18px rgba(0,255,102,0.25);
  opacity: 0.95;
}
/* mic stem + base */
#cssMicIcon::after{
  content:"";
  position:absolute;
  left: 50%;
  top: 42px;
  width: 34px;
  height: 18px;
  transform: translateX(-50%);
  border-radius: 12px;
  background:
    radial-gradient(60% 80% at 50% 0%, rgba(255,255,255,0.55), rgba(255,255,255,0) 60%),
    rgba(0,0,0,0.55);
  border: 1px solid rgba(255,255,255,0.14);
  box-shadow: 0 0 18px rgba(0,255,102,0.18);
}
EOF
}

write_runtime_patch_js(){
  log "Writing runtime patch js (lang/login pin + 10 langs + More/Less; mic once -> login; dropdown selects panel)"
  local out="${PUBLIC_DIR}/patch.runtime.js"
  backup_if_exists "$out"

  cat > "$out" <<'EOF'
/* CSS Studio runtime patch JS (v1.2.3) */
(function(){
  const LS = {
    lang: "css_lang",
    micGranted: "css_mic_granted_once",
    micDismissed: "css_mic_dismissed",
    lastPanel: "css_last_panel"
  };

  const byId = (id)=>document.getElementById(id);
  const qs = (s, r=document)=>r.querySelector(s);

  function safeJsonParse(s, fallback){
    try{ return JSON.parse(s); }catch(_){ return fallback; }
  }

  async function fetchJSON(url){
    const r = await fetch(url, { credentials:"include" }).catch(()=>null);
    if(!r) return null;
    const t = await r.text().catch(()=>null);
    if(!t) return null;
    try{ return JSON.parse(t); }catch(_){ return null; }
  }

  function ensureModal(){
    if(byId("cssMicModal")) return;
    const el = document.createElement("div");
    el.id = "cssMicModal";
    el.innerHTML = `
      <div class="card">
        <div class="row">
          <div id="cssMicIcon" aria-hidden="true"></div>
          <div style="flex:1; min-width:0">
            <p class="title" id="cssMicTitle">Enable Microphone</p>
            <p class="desc" id="cssMicDesc">Mic is needed to speak the wake word.</p>
          </div>
        </div>
        <div class="actions">
          <button id="cssMicLater">Later</button>
          <button id="cssMicEnable" class="primary">Enable</button>
        </div>
      </div>
    `;
    document.body.appendChild(el);

    byId("cssMicLater").addEventListener("click", ()=>{
      localStorage.setItem(LS.micDismissed, "1");
      el.classList.remove("show");
    });

    byId("cssMicEnable").addEventListener("click", async ()=>{
      const ok = await requestMic();
      if(ok){
        localStorage.setItem(LS.micGranted, "1");
        el.classList.remove("show");
        // If not logged-in, open login menu to guide user.
        openLoginMenu();
      }
    });
  }

  function setModalStrings(bundle){
    const t = byId("cssMicTitle");
    const d = byId("cssMicDesc");
    if(t) t.textContent = bundle.enableMic || "Enable Microphone";
    if(d) d.textContent = bundle.micTip || "Mic is needed to speak the wake word.";
    const b = byId("cssMicEnable");
    if(b) b.textContent = bundle.enableMic || "Enable";
    const later = byId("cssMicLater");
    if(later) later.textContent = (bundle.later || "Later");
  }

  async function requestMic(){
    try{
      const stream = await navigator.mediaDevices.getUserMedia({ audio:true });
      // stop immediately; we only need permission
      stream.getTracks().forEach(t=>t.stop());
      return true;
    }catch(e){
      console.warn("[cssstudio] mic denied:", e);
      return false;
    }
  }

  async function micPermissionState(){
    try{
      if(!navigator.permissions) return "unknown";
      const st = await navigator.permissions.query({ name:"microphone" });
      return st.state || "unknown";
    }catch(_){
      return "unknown";
    }
  }

  function showMicModalOnce(strings){
    ensureModal();
    setModalStrings(strings);
    const modal = byId("cssMicModal");
    const already = localStorage.getItem(LS.micGranted) === "1";
    const dismissed = localStorage.getItem(LS.micDismissed) === "1";
    if(already || dismissed) return;
    modal.classList.add("show");
  }

  function currentLang(){
    return localStorage.getItem(LS.lang) || "en";
  }

  function applySlogan(strings){
    // Try to find slogan node (your homepage line)
    const slogan = qs(".slogan") || qs(".tagline") || Array.from(document.querySelectorAll("div, p, span")).find(x => (x.textContent||"").includes('Say "CSS"'));
    if(slogan && strings.slogan) slogan.textContent = strings.slogan;
  }

  function ensureLangLoginHandlers(panels, stringsAll){
    const langBtn = byId("langBtn");
    const langMenu = byId("langMenu");
    const userBtn = byId("userBtn");
    const userMenu = byId("userMenu");

    if(!langBtn || !langMenu || !userBtn || !userMenu) return;

    // Build language list (default 10 + More/Less)
    const ALL_LANGS = [
      "en","zh","es","fr","de","ja","ko","it","pt","ru",
      "ar","hi","tr","vi","th","id","ms","nl","sv","da",
      "no","fi","pl","cs","uk","he","fa","ur","bn","ta",
      "te","mr","gu","pa","ml","kn","si","my","km","lo",
      "el","ro","hu","bg","sr","hr","sk","sl","lt","lv",
      "et","sw","zu","af","fil"
    ];

    let expanded = false;

    function langLabel(code){
      try{
        const dn = new Intl.DisplayNames([currentLang()], { type:"language" });
        return dn.of(code) || code.toUpperCase();
      }catch(_){
        return code.toUpperCase();
      }
    }

    function renderLangMenu(){
      const top10 = ALL_LANGS.slice(0,10);
      const list = expanded ? ALL_LANGS : top10;
      const more = (stringsAll[currentLang()]?.more) || "More";
      const less = (stringsAll[currentLang()]?.less) || "Less";
      const toggleText = expanded ? less : more;

      langMenu.innerHTML = `
        <div class="menuCard" style="min-width: 220px; padding:10px;">
          <div style="display:flex; flex-direction:column; gap:6px;">
            ${list.map(code => `
              <button class="pill" data-lang="${code}" style="text-align:left; width:100%; justify-content:flex-start;">
                ${langLabel(code)}
              </button>
            `).join("")}
            <div style="height:6px;"></div>
            <button class="pill" id="cssLangToggle" style="opacity:0.9; width:100%; justify-content:center;">
              ${toggleText}
            </button>
          </div>
        </div>
      `;

      const toggle = byId("cssLangToggle");
      if(toggle){
        toggle.addEventListener("click", (e)=>{
          e.stopPropagation();
          expanded = !expanded;
          renderLangMenu();
        });
      }

      langMenu.querySelectorAll("button[data-lang]").forEach(btn=>{
        btn.addEventListener("click", (e)=>{
          e.stopPropagation();
          const code = btn.getAttribute("data-lang") || "en";
          localStorage.setItem(LS.lang, code);
          langBtn.textContent = (code || "EN").toUpperCase();
          hideMenu(langMenu);
          // Apply local strings (EN/ZH guaranteed); others keep EN but language label changes.
          const bundle = stringsAll[code] || stringsAll.en || {};
          applySlogan(bundle);
          // mic modal strings update
          setModalStrings(bundle);
        });
      });
    }

    // Panels for login dropdown (always available)
    function renderUserMenu(){
      const isAuthed = !!(document.cookie||"").match(/cssstudio|session|auth/i); // best-effort
      const s = stringsAll[currentLang()] || stringsAll.en || {};
      const loginText = s.login || "Login";

      const providers = [
        { id:"google", title:"Google",  href:"/api/auth/google" },
        { id:"github", title:"GitHub",  href:"/api/auth/github" },
        { id:"facebook", title:"Facebook", href:"/api/auth/facebook" },
        { id:"twitter", title:"X / Twitter", href:"/api/auth/twitter" }
      ];

      userMenu.innerHTML = `
        <div class="menuCard" style="min-width: 260px; padding:10px;">
          <div style="display:flex; flex-direction:column; gap:8px;">
            <div style="color:rgba(255,255,255,0.70); font-size:12px; padding:2px 6px;">
              ${isAuthed ? "Panels" : loginText}
            </div>

            ${isAuthed ? "" : `
              <div style="display:flex; flex-direction:column; gap:6px;">
                ${providers.map(p=>`
                  <a class="pill" href="${p.href}" style="text-decoration:none; display:flex; justify-content:space-between; align-items:center;">
                    <span>${p.title}</span><span style="opacity:0.7">→</span>
                  </a>
                `).join("")}
              </div>
              <div style="height:8px"></div>
            `}

            <div style="display:flex; flex-direction:column; gap:6px;">
              ${panels.filter(x=>x.id!=="home").map(p=>`
                <button class="pill" data-panel="${p.path}" style="text-align:left; width:100%; justify-content:flex-start;">
                  ${p.title}
                </button>
              `).join("")}
            </div>
          </div>
        </div>
      `;

      // Selecting a panel hides menu immediately, then navigates
      userMenu.querySelectorAll("button[data-panel]").forEach(btn=>{
        btn.addEventListener("click", (e)=>{
          e.stopPropagation();
          const path = btn.getAttribute("data-panel");
          if(path){
            localStorage.setItem(LS.lastPanel, path);
            hideMenu(userMenu);
            window.location.href = path;
          }
        });
      });
    }

    function showMenu(menu){
      menu.classList.remove("hidden");
      menu.style.display = "block";
    }
    function hideMenu(menu){
      menu.classList.add("hidden");
      menu.style.display = "none";
    }

    // expose for mic flow
    window.__cssstudio_openLoginMenu = function(){
      renderUserMenu();
      showMenu(userMenu);
    };

    // initial labels
    langBtn.textContent = currentLang().toUpperCase();

    renderLangMenu();
    renderUserMenu();

    langBtn.addEventListener("click", (e)=>{
      e.stopPropagation();
      const open = !langMenu.classList.contains("hidden");
      if(open){ hideMenu(langMenu); return; }
      renderLangMenu();
      showMenu(langMenu);
      hideMenu(userMenu);
    });

    userBtn.addEventListener("click", (e)=>{
      e.stopPropagation();
      const open = !userMenu.classList.contains("hidden");
      if(open){ hideMenu(userMenu); return; }
      renderUserMenu();
      showMenu(userMenu);
      hideMenu(langMenu);
    });

    // close menus on outside click
    document.addEventListener("click", ()=>{
      hideMenu(langMenu);
      hideMenu(userMenu);
    });

    // fix: dropdown never covers panels → menus are floating, but we also auto-hide on scroll/touch
    window.addEventListener("scroll", ()=>{
      hideMenu(langMenu);
      hideMenu(userMenu);
    }, { passive:true });

    // Fix button label after login: best-effort show email/avatar if present in DOM somewhere
    const possible = qs("[data-user-email]") || qs(".userEmail") || qs(".profileEmail");
    if(possible && (possible.textContent||"").includes("@")){
      userBtn.textContent = (possible.textContent||"").trim();
    }
  }

  function openLoginMenu(){
    if(typeof window.__cssstudio_openLoginMenu === "function"){
      window.__cssstudio_openLoginMenu();
    }
  }

  // Audio-reactive aura (more sensitive after mic permission)
  function attachAudioReactive(){
    const logo = byId("logo");
    if(!logo) return;

    async function startAnalyser(){
      try{
        const stream = await navigator.mediaDevices.getUserMedia({ audio:true });
        const ctx = new (window.AudioContext || window.webkitAudioContext)();
        const src = ctx.createMediaStreamSource(stream);
        const analyser = ctx.createAnalyser();
        analyser.fftSize = 2048;
        src.connect(analyser);

        const data = new Uint8Array(analyser.frequencyBinCount);

        function tick(){
          analyser.getByteFrequencyData(data);
          let sum = 0;
          for(let i=0;i<data.length;i++) sum += data[i];
          const avg = sum / data.length; // 0..255

          // make it VERY sensitive as requested:
          // gentle voice should still trigger big change.
          const v = Math.min(1, Math.max(0, (avg - 6) / 35)); // aggressive normalization
          if(v > 0.10){
            logo.classList.add("listening");
            if(v > 0.35) logo.classList.add("strong"); else logo.classList.remove("strong");
            // boost glow via inline filter
            const boost = 1 + v * 2.2;
            logo.style.transform = `translateZ(0) scale(${1 + v*0.02})`;
            logo.style.boxShadow = `
              0 0 0 1px rgba(255,255,255,0.10) inset,
              0 0 0 2px rgba(0,255,102,${0.12 + v*0.20}) inset,
              0 18px 60px rgba(0,0,0,0.55),
              0 0 ${80 + v*220}px rgba(0,255,102,${0.22 + v*0.50})
            `;
            logo.style.filter = `drop-shadow(0 0 ${18 + v*28}px rgba(0,255,102,${0.22 + v*0.6}))`;
          }else{
            logo.classList.remove("listening","strong");
            logo.style.transform = "translateZ(0)";
            logo.style.boxShadow = "";
            logo.style.filter = "";
          }
          requestAnimationFrame(tick);
        }
        tick();
      }catch(e){
        console.warn("[cssstudio] analyser not available:", e);
      }
    }

    // start only if already granted once (so we don't spam prompts)
    if(localStorage.getItem(LS.micGranted)==="1"){
      startAnalyser();
    }
  }

  async function init(){
    // Pull server-provided panels + strings (EN/ZH)
    const uiPanels = await fetchJSON("/api/ui/panels");
    const uiStrings = await fetchJSON("/api/ui/strings");
    const panels = uiPanels?.panels || [];
    const stringsAll = uiStrings?.strings || { en:{}, zh:{} };

    // Apply EN default slogan immediately (then override by chosen language)
    const lang = currentLang();
    const bundle = stringsAll[lang] || stringsAll.en || {};
    applySlogan(bundle);

    // ensure menus pinned & correct behavior
    ensureLangLoginHandlers(panels, stringsAll);

    // mic prompt:
    // - show once on homepage (or any panel) if not granted/dismissed
    // - if permission already granted, do not show again
    const perm = await micPermissionState();
    if(perm === "granted"){
      localStorage.setItem(LS.micGranted, "1");
    }else{
      showMicModalOnce(bundle);
    }

    // audio-reactive logo (only after permission granted once)
    attachAudioReactive();

    // FIX: logo sub text overlap on some layouts → enforce centering stack
    const logo = byId("logo");
    if(logo){
      logo.style.display = "grid";
      logo.style.alignContent = "center";
      logo.style.justifyItems = "center";
    }
  }

  // Run after DOM ready
  if(document.readyState === "loading"){
    document.addEventListener("DOMContentLoaded", init);
  }else{
    init();
  }
})();
EOF
}

npm_install(){
  [ -f "${WEB_DIR}/package.json" ] || fatal "Missing ${WEB_DIR}/package.json"
  log "npm install..."
  chown -R www-data:www-data "$WEB_DIR" || true
  (cd "$WEB_DIR" && sudo -u www-data npm install --silent) || (cd "$WEB_DIR" && npm install)
}

start_service(){
  log "Stopping service..."
  systemctl stop "${APP_NAME}" >/dev/null 2>&1 || true

  # always heal env right before starting
  heal_env_file

  local port
  port="$(grep -E '^PORT=' "$ENV_FILE" 2>/dev/null | tail -n1 | sed -E 's/^PORT=//')"
  port="${port:-$PORT_DEFAULT}"
  kill_port "$port"

  log "Starting..."
  systemctl daemon-reload
  systemctl start "${APP_NAME}" || {
    log "Service failed to start. Showing recent logs:"
    systemctl status "${APP_NAME}" --no-pager -l | sed -n '1,140p' || true
    journalctl -u "${APP_NAME}" --no-pager -n 220 || true
    exit 1
  }
}

self_check(){
  log "Self-checking endpoints..."
  sleep 1
  curl -sS "http://${HOST_DEFAULT}:${PORT_DEFAULT}/api/health" | sed -n '1,80p' || true
  curl -sS -I "https://${DOMAIN}/" | sed -n '1,20p' || true
  curl -sS "https://${DOMAIN}/api/ui/panels" | sed -n '1,120p' || true
}

main(){
  if [ "${1:-}" != "deploy" ]; then usage; exit 1; fi
  need_root
  ensure_tools
  ensure_dirs

  heal_env_file

  log "node: $(node -v)"
  write_prestart
  write_systemd

  patch_server_cjs
  patch_index_html
  write_runtime_patch_css
  write_runtime_patch_js

  npm_install
  write_nginx_site
  start_service
  self_check

  log "DONE (v1.2.3)."
  log "If service fails: journalctl -u ${APP_NAME} --no-pager -n 200"
  log "If env was broken: sed -n '1,120p' ${ENV_FILE}"
}

main "$@"