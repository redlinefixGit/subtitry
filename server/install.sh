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
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1
# Пакеты ставим только при первом запуске: повторная установка может перезапустить coturn и оборвать звонки.
node_ok() { command -v node >/dev/null && [ "$(node -p 'process.versions.node.split(".")[0]')" -ge 18 ]; }
if ! node_ok || ! command -v npm >/dev/null || ! command -v git >/dev/null; then
  apt-get update -q
  apt-get install -y -q nodejs npm git
fi
node_ok || { echo "Нужен Node.js 18 или новее, установлен $(node -v 2>/dev/null || echo 'никакой')"; exit 1; }
id subtitry >/dev/null 2>&1 || useradd --system --home "$APP" --shell /usr/sbin/nologin subtitry
if [ -d "$APP/.git" ]; then git -C "$APP" fetch -q origin && git -C "$APP" reset -q --hard origin/main; else git clone -q "$REPO" "$APP"; fi
( cd "$APP/server" && npm ci --omit=dev --no-audit --no-fund )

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

# --- 2а. Ключ Apple для вызовов на iPhone (необязательно) --------------------
# Файл ключа APNs (.p8) кладётся заранее:  scp AuthKey_XXXX.p8 root@сервер:/etc/subtitry/apns.p8
APNS=/etc/subtitry/apns.p8
if [ -f "$APNS" ]; then
  chown subtitry:subtitry "$APNS"; chmod 600 "$APNS"
  if ! grep -q '^APNS_KEY_ID=' "$ENVF"; then
    echo
    read -r -p "Key ID ключа APNs (10 символов, виден в имени файла AuthKey_XXXXXXXXXX.p8): " AKID
    read -r -p "Team ID (10 символов, developer.apple.com → Membership details): " ATEAM
    if [[ "$AKID" =~ ^[A-Z0-9]{10}$ && "$ATEAM" =~ ^[A-Z0-9]{10}$ ]]; then
      printf 'APNS_KEY_PATH=%s\nAPNS_KEY_ID=%s\nAPNS_TEAM_ID=%s\nAPNS_BUNDLE=pro.redlinefix.subtitry\n' "$APNS" "$AKID" "$ATEAM" >> "$ENVF"
    else
      echo "Key ID или Team ID не похожи на правду, вызовы на iPhone пока не настроены. Запустите скрипт снова."
    fi
  fi
else
  echo "Ключ Apple ($APNS) не найден: вызовы на iPhone пока выключены, остальное работает."
fi

# --- 2б. Telegram: сообщение, когда звонит дед (необязательно) --------------
if ! grep -q '^TELEGRAM_BOT_TOKEN=' "$ENVF" && [ -t 0 ]; then
  echo
  echo "Сообщения в Telegram, когда звонит дед. Создайте бота у @BotFather (команда /newbot) и вставьте его токен."
  read -r -s -p "Токен бота (Enter — пропустить): " TGT; echo
  if [[ "$TGT" =~ ^[0-9]{5,}:[A-Za-z0-9_-]{30,}$ ]]; then
    echo "Теперь откройте своего бота в Telegram и отправьте ему любое сообщение, например /start."
    read -r -p "Отправили? Нажмите Enter… " _
    CHAT=""
    for i in 1 2 3 4 5 6; do
      CHAT=$(curl -fsS --max-time 10 "https://api.telegram.org/bot$TGT/getUpdates" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const u=JSON.parse(d).result||[];for(let i=u.length-1;i>=0;i--){const m=u[i].message||u[i].my_chat_member;if(m&&m.chat&&m.chat.type==="private"){console.log(m.chat.id);return}}}catch(e){}})' || true)
      [ -n "$CHAT" ] && break; sleep 3
    done
    if [ -n "$CHAT" ]; then
      printf 'TELEGRAM_BOT_TOKEN=%s\nTELEGRAM_CHAT_ID=%s\n' "$TGT" "$CHAT" >> "$ENVF"
      curl -fsS --max-time 10 -H 'Content-Type: application/json' -d "{\"chat_id\":$CHAT,\"text\":\"Готово: сюда будут приходить сообщения, когда звонит дед.\"}" "https://api.telegram.org/bot$TGT/sendMessage" >/dev/null && echo "Telegram настроен, бот прислал проверочное сообщение."
    else
      echo "Не нашёл вашего сообщения боту. Отправьте ему /start и запустите скрипт снова."
    fi
  elif [ -n "$TGT" ]; then
    echo "Токен не похож на токен бота, Telegram пока не настроен."
  fi
  unset TGT
fi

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
StateDirectory=subtitry

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable subtitry-server
if command -v ufw >/dev/null; then ufw allow "$PORT/tcp"; fi
/etc/letsencrypt/renewal-hooks/deploy/subtitry.sh
sleep 2

systemctl restart subtitry-server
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
