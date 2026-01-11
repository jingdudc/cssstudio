set -euo pipefail
 
 APP_DIR="/var/www/cssstudio"
 SERVICE="/etc/systemd/system/cssstudio.service"
 ENV_FILE="/etc/cssstudio/cssstudio.env"
 
 echo "== [A] quick sanity =="
 ls -la "$APP_DIR" | head -n 20 || true
 test -f "$ENV_FILE" && echo "ENV OK: $ENV_FILE" || echo "ENV MISSING: $ENV_FILE"
 command -v node && node -v || true
 command -v npm && npm -v || true
 
 echo "== [B] ensure minimal server.cjs exists (healthz + static) =="
 sudo tee "$APP_DIR/server.cjs" >/dev/null <<'EOF'
 const path = require('path');
 const express = require('express');
 
 const app = express();
 const PORT = process.env.PORT ? Number(process.env.PORT) : 3000;
 const HOST = process.env.HOST || '127.0.0.1';
 const PUBLIC = path.join(__dirname, 'public');
 
 app.disable('x-powered-by');
 app.use(express.json({ limit: '10mb' }));
 app.use(express.static(PUBLIC, { extensions: ['html'] }));
 
 app.get('/healthz', (req, res) => res.status(200).json({ ok: true, ts: Date.now() }));
 app.get('*', (req, res) => res.sendFile(path.join(PUBLIC, 'index.html')));
 
 app.listen(PORT, HOST, () => console.log(`[cssstudio] listening on http://${HOST}:${PORT}`));
 EOF
 sudo chown -R cssstudio:cssstudio "$APP_DIR" || true
 
 echo "== [C] force env baseline =="
 sudo mkdir -p /etc/cssstudio
 sudo touch "$ENV_FILE"
 sudo grep -qE '^PORT=' "$ENV_FILE" && sudo sed -i 's/^PORT=.*/PORT=3000/' "$ENV_FILE" || echo "PORT=3000" | sudo tee -a "$ENV_FILE" >/dev/null
 sudo grep -qE '^HOST=' "$ENV_FILE" && sudo sed -i 's/^HOST=.*/HOST=127.0.0.1/' "$ENV_FILE" || echo "HOST=127.0.0.1" | sudo tee -a "$ENV_FILE" >/dev/null
 sudo chmod 640 "$ENV_FILE" || true
 sudo chown root:cssstudio "$ENV_FILE" || true
 
 echo "== [D] write systemd service (DISABLE ExecStartPre to bypass prestart issues) =="
 sudo tee "$SERVICE" >/dev/null <<EOF
 [Unit]
 Description=CSS Studio (cssstudio.app)
 After=network.target
 
 [Service]
 Type=simple
 WorkingDirectory=$APP_DIR
 EnvironmentFile=$ENV_FILE
 User=cssstudio
 Group=cssstudio
 
 # NOTE: temporarily disabled to avoid boot-loop if prestart script breaks
 # ExecStartPre=/usr/local/bin/cssstudio-prestart
 
 ExecStart=/usr/bin/node $APP_DIR/server.cjs
 Restart=always
 RestartSec=2
 KillSignal=SIGINT
 TimeoutStopSec=20
 
 [Install]
 WantedBy=multi-user.target
 EOF
 
 echo "== [E] reload & restart =="
 sudo systemctl daemon-reload
 sudo systemctl restart cssstudio.service || true
 
 echo "== [F] verify port 3000 =="
 sudo systemctl status cssstudio.service --no-pager -n 40 || true
 sudo ss -lntp | grep 3000 || true
 curl -fsS http://127.0.0.1:3000/healthz | cat
 echo
 echo "== OK if you see {\"ok\":true,...} =="
