#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# CSS Studio Mother Script (stable) — Static homepage + Nginx 443
# - Writes /var/www/cssstudio/public/{index.html,assets/app.css,assets/app.js}
# - Uses 2 images: /var/www/cssstudio/public/assets/a.webp and b.webp
# - Ensures nginx listens on 80 + 443 by default (self-signed fallback)
# - Requests microphone permission (auto attempt + click-to-enable fallback)
#
# Usage:
#   sudo bash cssstudio.sh deploy
#
# Optional env:
#   NO_NGINX=1                # do NOT touch nginx
#   CERTBOT_EMAIL=you@domain  # if set, try Let's Encrypt (certbot) once
#   DOMAIN=cssstudio.app
#   WEB_ROOT=/var/www/cssstudio/public
#   SITE_CONF=/etc/nginx/sites-available/cssstudio.app
# ============================================================

APP_NAME="cssstudio_mother"
VERSION="1.4.0-stable-ssl443"

DOMAIN="${DOMAIN:-cssstudio.app}"
WEB_ROOT="${WEB_ROOT:-/var/www/cssstudio/public}"
ASSETS_DIR="${WEB_ROOT}/assets"
SITE_CONF="${SITE_CONF:-/etc/nginx/sites-available/cssstudio.app}"
ENV_FILE="/etc/cssstudio/cssstudio.env"

log() { echo "[$APP_NAME] $*"; }
die() { echo "[$APP_NAME] ERROR: $*" >&2; exit 1; }

need_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "Please run as root: sudo bash cssstudio.sh deploy"
  fi
}

install_deps() {
  log "Installing deps (nginx/curl/ca-certificates/python3)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y nginx curl ca-certificates python3
}

ensure_dirs() {
  mkdir -p "$WEB_ROOT" "$ASSETS_DIR" /etc/cssstudio
  chown -R www-data:www-data "$WEB_ROOT" || true
}

write_static_files() {
  log "Writing static-only homepage (2 images + mic) into $WEB_ROOT"

  # ---- CSS
  cat > "${ASSETS_DIR}/app.css" <<'CSS'
:root{
  --bg:#000;
  --text:rgba(255,255,255,.70);

  /* Default sizes (can be overridden by URL params in app.js) */
  --orb-desktop-vmin: 22; /* ~ desktop: orb about 1/5 screen feel */
  --orb-mobile-vmin: 34;  /* ~ mobile: orb about 1/3 screen feel */

  --swap-ms: 1600;        /* image swap duration */
  --fade-ms: 800;         /* cross-fade duration */
}

html,body{
  margin:0; padding:0;
  width:100%; height:100%;
  background:var(--bg);
  overflow:hidden;
  font-family: ui-sans-serif, system-ui, -apple-system, Segoe UI, Roboto, Helvetica, Arial;
}

#stage{
  position:fixed;
  inset:0;
  display:flex;
  align-items:center;
  justify-content:center;
  background:#000;
}

#orbWrap{
  position:relative;
  /* we DO NOT crop the image */
  width: min(calc(var(--orbSize) * 1vmin), 520px);
  height: auto;
}

#orbWrap img{
  display:block;
  width:100%;
  height:auto;
  user-select:none;
  -webkit-user-drag:none;
}

.layer{
  position:absolute;
  inset:0;
  opacity:0;
  transition: opacity var(--fade-ms) ease;
}
.layer.isOn{ opacity:1; }

#status{
  position:fixed;
  left:14px; top:12px;
  padding:6px 10px;
  border-radius:999px;
  font-size:12px;
  color:rgba(255,255,255,.85);
  background:rgba(255,255,255,.08);
  backdrop-filter: blur(8px);
  -webkit-backdrop-filter: blur(8px);
  pointer-events:none;
}

#tap{
  position:fixed;
  left:14px; top:44px;
  padding:8px 12px;
  border-radius:12px;
  font-size:12px;
  color:rgba(255,255,255,.88);
  background:rgba(255,255,255,.10);
  border:1px solid rgba(255,255,255,.12);
  backdrop-filter: blur(10px);
  -webkit-backdrop-filter: blur(10px);
  cursor:pointer;
  display:none;
}

#tap.show{ display:inline-block; }

@media (max-width: 800px){
  #status{ top:10px; left:12px; }
  #tap{ top:42px; left:12px; }
}
CSS

  # ---- JS
  cat > "${ASSETS_DIR}/app.js" <<'JS'
(() => {
  const qs = new URLSearchParams(location.search);

  // URL params:
  // ?desktop=22&mobile=34&swap=1600&fade=800
  // desktop/mobile are "vmin units" (bigger number => bigger image)
  const desktop = clampNum(qs.get('desktop'), 8, 60, 22);
  const mobile  = clampNum(qs.get('mobile'),  10, 70, 34);
  const swapMs  = clampNum(qs.get('swap'),    200, 10000, 1600);
  const fadeMs  = clampNum(qs.get('fade'),    80,  6000,  800);

  const root = document.documentElement;
  root.style.setProperty('--swap-ms', `${swapMs}`);
  root.style.setProperty('--fade-ms', `${fadeMs}`);

  const statusEl = document.getElementById('status');
  const tapBtn   = document.getElementById('tap');
  const aImg     = document.getElementById('imgA');
  const bImg     = document.getElementById('imgB');

  // Size rule: use vmin to keep it balanced on any aspect ratio
  function applySize(){
    const isMobile = matchMedia('(max-width: 800px)').matches;
    root.style.setProperty('--orbSize', String(isMobile ? mobile : desktop));
  }
  addEventListener('resize', applySize, {passive:true});
  applySize();

  // Ensure two layers overlap perfectly (same intrinsic size)
  // No crop; images are full-frame, so edges blend with black.
  aImg.classList.add('layer','isOn');
  bImg.classList.add('layer');

  // Preload second image before starting
  let ready = {a:false, b:false};
  aImg.addEventListener('load', () => { ready.a = true; maybeStart(); }, {once:true});
  bImg.addEventListener('load', () => { ready.b = true; maybeStart(); }, {once:true});

  // If cached, load may have already happened
  if (aImg.complete) ready.a = true;
  if (bImg.complete) ready.b = true;

  let t = null;
  let showingA = true;

  function maybeStart(){
    if (!ready.a || !ready.b) return;
    if (t) return;
    t = setInterval(() => {
      showingA = !showingA;
      aImg.classList.toggle('isOn', showingA);
      bImg.classList.toggle('isOn', !showingA);
    }, swapMs);
  }

  // -------------------------
  // Microphone permission
  // -------------------------
  let audioCtx = null;
  let analyser = null;
  let raf = null;

  function setStatus(txt){
    statusEl.textContent = txt;
  }

  async function initMic(){
    tapBtn.classList.remove('show');

    try{
      // iOS Safari often requires user gesture. We try anyway:
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: {
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true
        }
      });

      setStatus('Mic: granted');

      audioCtx = audioCtx || new (window.AudioContext || window.webkitAudioContext)();
      const src = audioCtx.createMediaStreamSource(stream);
      analyser = audioCtx.createAnalyser();
      analyser.fftSize = 2048;
      src.connect(analyser);

      // Use audio level to modulate swap speed subtly (optional)
      // But we keep it simple: just confirm mic works.
      runMeter();

    }catch(e){
      setStatus('Mic: click to enable');
      tapBtn.classList.add('show');
    }
  }

  function runMeter(){
    if (!analyser) return;
    const data = new Uint8Array(analyser.fftSize);
    const loop = () => {
      analyser.getByteTimeDomainData(data);
      // compute RMS
      let sum = 0;
      for (let i=0;i<data.length;i++){
        const v = (data[i]-128)/128;
        sum += v*v;
      }
      const rms = Math.sqrt(sum/data.length);

      // Optional: when voice loud, swap faster a bit (illusion of "reacting")
      // Keep stable to avoid nausea.
      const target = clampNum(qs.get('swap'), 200, 10000, 1600);
      const fast = Math.max(260, target * 0.55);
      const loud = rms > clampNum(qs.get('thr'), 0.01, 0.40, 0.06);

      if (t){
        // adjust interval only when state changes to avoid thrash
        if (loud && t._mode !== 'fast'){
          clearInterval(t);
          t = setInterval(toggle, fast);
          t._mode = 'fast';
        } else if (!loud && t._mode !== 'normal'){
          clearInterval(t);
          t = setInterval(toggle, target);
          t._mode = 'normal';
        }
      }

      raf = requestAnimationFrame(loop);
    };
    raf = requestAnimationFrame(loop);
  }

  function toggle(){
    showingA = !showingA;
    aImg.classList.toggle('isOn', showingA);
    bImg.classList.toggle('isOn', !showingA);
  }

  function clampNum(x, min, max, dflt){
    const n = Number(x);
    if (!Number.isFinite(n)) return dflt;
    return Math.min(max, Math.max(min, n));
  }

  // Try on load once
  // If blocked, user can click "Enable Mic"
  initMic();

  // User gesture fallback (mobile Safari policy)
  const gesture = () => initMic();
  window.addEventListener('pointerdown', gesture, {once:true});
  window.addEventListener('keydown', gesture, {once:true});

  tapBtn.addEventListener('click', () => initMic());
})();
JS

  # ---- HTML
  cat > "${WEB_ROOT}/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>CSS Studio</title>
  <meta name="theme-color" content="#000000" />

  <!-- Keep mic permissive on supporting browsers -->
  <meta http-equiv="Permissions-Policy" content="microphone=(self)" />

  <link rel="preload" as="image" href="/assets/a.webp" />
  <link rel="preload" as="image" href="/assets/b.webp" />
  <link rel="stylesheet" href="/assets/app.css" />
</head>
<body>
  <div id="stage">
    <div id="orbWrap" aria-label="CSS Studio Orb">
      <!-- Two full-frame images, overlapped; NO crop -->
      <img id="imgA" src="/assets/a.webp" alt="" />
      <img id="imgB" src="/assets/b.webp" alt="" />
    </div>
  </div>

  <div id="status">Mic: requesting…</div>
  <button id="tap" type="button">Enable mic</button>

  <script src="/assets/app.js" defer></script>
</body>
</html>
HTML

  # Permissions
  chown -R www-data:www-data "$WEB_ROOT" || true
  chmod -R a+rX "$WEB_ROOT" || true
  log "wrote ${ASSETS_DIR}/app.css"
  log "wrote ${ASSETS_DIR}/app.js"
  log "wrote ${WEB_ROOT}/index.html"

  # Note for user
  log "Put your images here (recommended webp):"
  log "  ${ASSETS_DIR}/a.webp"
  log "  ${ASSETS_DIR}/b.webp"
  log "Tune size by URL:"
  log "  https://${DOMAIN}/?desktop=22&mobile=34&swap=1600&fade=800&thr=0.06"
}

ensure_ufw_443() {
  if command -v ufw >/dev/null 2>&1; then
    sudo ufw allow 80/tcp >/dev/null 2>&1 || true
    sudo ufw allow 443/tcp >/dev/null 2>&1 || true
    sudo ufw reload >/dev/null 2>&1 || true
  fi
}

ensure_ssl_material() {
  # Prefer Let's Encrypt if CERTBOT_EMAIL provided and cert missing
  local le_dir="/etc/letsencrypt/live/${DOMAIN}"
  local ssl_dir="/etc/nginx/ssl"
  mkdir -p "$ssl_dir"

  if [[ -d "$le_dir" && -f "$le_dir/fullchain.pem" && -f "$le_dir/privkey.pem" ]]; then
    echo "LE"
    return 0
  fi

  if [[ -n "${CERTBOT_EMAIL:-}" ]]; then
    log "CERTBOT_EMAIL set; trying Let's Encrypt (non-interactive). If it fails, will fallback to self-signed."
    apt-get install -y certbot python3-certbot-nginx >/dev/null 2>&1 || true
    # We run certbot, but don't let it auto-edit nginx; we just want certs:
    if certbot certonly --webroot -w "$WEB_ROOT" \
        -d "$DOMAIN" -d "www.${DOMAIN}" \
        --agree-tos -m "$CERTBOT_EMAIL" --non-interactive; then
      if [[ -f "$le_dir/fullchain.pem" && -f "$le_dir/privkey.pem" ]]; then
        echo "LE"
        return 0
      fi
    fi
  fi

  # Self-signed fallback (always available, keeps 443 listening)
  local crt="${ssl_dir}/${DOMAIN}.self.crt"
  local key="${ssl_dir}/${DOMAIN}.self.key"
  if [[ ! -f "$crt" || ! -f "$key" ]]; then
    log "Generating self-signed cert (fallback) for 443..."
    openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$key" -out "$crt" -days 3650 \
      -subj "/CN=${DOMAIN}" >/dev/null 2>&1
    chmod 600 "$key" || true
  fi
  echo "SELF"
}

write_nginx_conf() {
  local mode="$1" # LE or SELF

  local cert_path key_path
  if [[ "$mode" == "LE" ]]; then
    cert_path="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem"
    key_path="/etc/letsencrypt/live/${DOMAIN}/privkey.pem"
  else
    cert_path="/etc/nginx/ssl/${DOMAIN}.self.crt"
    key_path="/etc/nginx/ssl/${DOMAIN}.self.key"
  fi

  cat > "$SITE_CONF" <<NGINX
server {
  listen 80;
  server_name ${DOMAIN} www.${DOMAIN};
  return 301 https://\$host\$request_uri;
}

server {
  listen 443 ssl http2;
  server_name ${DOMAIN} www.${DOMAIN};

  root ${WEB_ROOT};
  index index.html;

  ssl_certificate     ${cert_path};
  ssl_certificate_key ${key_path};

  # Microphone permission hint (actual prompts still depend on browser rules)
  add_header Permissions-Policy "microphone=(self)" always;
  add_header X-Content-Type-Options nosniff always;

  location = / {
    try_files /index.html =404;
  }

  location /assets/ {
    try_files \$uri =404;
    expires 1h;
    add_header Cache-Control "public, max-age=3600";
  }

  location / {
    try_files \$uri \$uri/ =404;
  }
}
NGINX

  ln -sf "$SITE_CONF" /etc/nginx/sites-enabled/cssstudio.app
  rm -f /etc/nginx/sites-enabled/default || true
}

reload_nginx() {
  nginx -t
  systemctl reload nginx
  systemctl restart nginx || true
}

local_checks() {
  log "Local checks:"
  curl -sS -I http://127.0.0.1/ | sed -n '1,12p' || true
  curl -sS -I http://127.0.0.1/assets/app.css | sed -n '1,12p' || true
  curl -sS -I http://127.0.0.1/assets/app.js | sed -n '1,12p' || true
  # 443 check
  curl -k -sS -I https://127.0.0.1/ | sed -n '1,12p' || true
  ss -lntp | egrep ':(80|443)\b' || true
}

deploy() {
  need_root
  log "CSS Studio ${VERSION} deploy"
  install_deps
  ensure_dirs
  write_static_files

  if [[ "${NO_NGINX:-0}" == "1" ]]; then
    log "NO_NGINX=1 set; skipping nginx changes."
  else
    ensure_ufw_443
    local mode
    mode="$(ensure_ssl_material)"
    log "SSL mode: ${mode} (443 will be ON)"
    write_nginx_conf "$mode"
    reload_nginx
  fi

  local_checks
  log "DONE. Open:"
  log "  https://${DOMAIN}/"
  log "Tune size by URL (vmin units):"
  log "  https://${DOMAIN}/?desktop=22&mobile=34"
}

cmd="${1:-}"
case "$cmd" in
  deploy) deploy ;;
  *)
    echo "Usage: sudo bash cssstudio.sh deploy"
    exit 2
    ;;
esac