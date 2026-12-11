#!/usr/bin/env bash
# Установка и обновление сервера распознавания «Субтитров» на том же сервере, где coturn.
# Запускать от root в интерактивном терминале: bash install.sh [домен]
# Повторный запуск обновляет код и перезапускает сервис; ключи при этом не меняются.
set -euo pipefail

DOMAIN="${1:-turn.redlinefix.pro}"
PORT=8443
APP=/opt/subtitry
ENVF=/etc/subtitry/env
CERTS=/etc/subtitry/certs
REPO=https://github.com/redlinefixGit/subtitry.git

[ "$(id -u)" -eq 0 ] || { echo "Запускать от root"; exit 1; }
[ -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ] || { echo "Нет сертификата для $DOMAIN: сначала ставится TURN (setup-turn.sh)"; exit 1; }

# --- 1. Пакеты и код ---------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q nodejs npm git
id subtitry >/dev/null 2>&1 || useradd --system --home "$APP" --shell /usr/sbin/nologin subtitry
if [ -d "$APP/.git" ]; then git -C "$APP" pull -q --ff-only; else git clone -q "$REPO" "$APP"; fi
( cd "$APP/server" && npm install --omit=dev --no-audit --no-fund )

# --- 2. Ключи (создаются один раз) -------------------------------------------
mkdir -p /etc/subtitry "$CERTS"
if [ ! -f "$ENVF" ]; then
  echo
  read -r -s -p "Вставьте ключ OpenAI (ввод не отображается) и нажмите Enter: " OAI; echo
  [ -n "$OAI" ] || { echo "Ключ пустой, останавливаюсь"; exit 1; }
  umask 077
  cat > "$ENVF" <<EOF
OPENAI_API_KEY=$OAI
SUBS_TOKEN=$(openssl rand -hex 24)
PORT=$PORT
TLS_CERT=$CERTS/fullchain.pem
TLS_KEY=$CERTS/privkey.pem
ORIGINS=https://redlinefixgit.github.io
EOF
  unset OAI
fi
chmod 600 "$ENVF"

# --- 3. Сертификат: копия для сервиса и перезапуск после продления -----------
cat > /etc/letsencrypt/renewal-hooks/deploy/subtitry.sh <<EOF
#!/bin/sh
set -e
install -o subtitry -g subtitry -m 0644 /etc/letsencrypt/live/$DOMAIN/fullchain.pem $CERTS/fullchain.pem
install -o subtitry -g subtitry -m 0600 /etc/letsencrypt/live/$DOMAIN/privkey.pem  $CERTS/privkey.pem
systemctl restart subtitry-server
EOF
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/subtitry.sh

# --- 4. Сервис ---------------------------------------------------------------
cat > /etc/systemd/system/subtitry-server.service <<EOF
[Unit]
Description=Subtitry speech recognition server
After=network-online.target
Wants=network-online.target

[Service]
User=subtitry
EnvironmentFile=$ENVF
WorkingDirectory=$APP/server
ExecStart=/usr/bin/node $APP/server/server.mjs
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable subtitry-server
ufw allow "$PORT/tcp"
/etc/letsencrypt/renewal-hooks/deploy/subtitry.sh
sleep 2

# --- 5. Проверка -------------------------------------------------------------
echo; echo "=== сервис"
systemctl is-active subtitry-server; systemctl is-enabled subtitry-server
echo "=== ответ по HTTPS"
curl -fsS --max-time 8 "https://$DOMAIN:$PORT/health" && echo || echo "ВНИМАНИЕ: сервер не отвечает на https://$DOMAIN:$PORT/health"
echo "=== журнал"
journalctl -u subtitry-server -n 5 --no-pager -o cat || true

echo
echo "Готово. В настройках say.html → «Распознавание речи»:"
echo "  адрес сервера: $DOMAIN:$PORT"
echo "  ключ доступа:  показать командой  grep SUBS_TOKEN $ENVF"
