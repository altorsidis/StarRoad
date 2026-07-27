#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# StarRoad host installer
# Target: Debian 12 / Ubuntu 22.04 or 24.04, existing native 3x-ui systemd install.
# It deliberately does NOT write directly to the 3x-ui SQLite database.

DOMAIN="${DOMAIN:-starroad.org}"
VPN_HOST="${VPN_HOST:-sub.starroad.org}"
MAIL_HOST="${MAIL_HOST:-mail.starroad.org}"
EXPECTED_IP="${EXPECTED_IP:-45.148.102.111}"
LE_EMAIL="${LE_EMAIL:-contact@starroad.org}"
SITE_ARCHIVE="${SITE_ARCHIVE:-${1:-/root/starroad_site_pdf_charts_fixed.zip}}"
SITE_BASE="/var/www/${DOMAIN}"
SITE_CURRENT="${SITE_BASE}/current"
ACME_ROOT="/var/www/letsencrypt"
NGINX_SITE="/etc/nginx/sites-available/${DOMAIN}"
MAIL_DIR="/opt/starroad-mail"
CONTACT_DIR="/opt/starroad-contact"
CONTACT_ENV="/etc/starroad-contact.env"
CONTACT_SERVICE="/etc/systemd/system/starroad-contact.service"
SECRETS_FILE="/root/starroad-install-secrets.txt"
PROFILE_DIR="/root/starroad-3xui"
VLESS_BACKEND_PORT="${VLESS_BACKEND_PORT:-10000}"
CONTACT_PORT="${CONTACT_PORT:-3001}"
DMS_IMAGE="${DMS_IMAGE:-ghcr.io/docker-mailserver/docker-mailserver:15.1.0}"

RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; BOLD=$'\033[1m'; RESET=$'\033[0m'
log(){ printf '%s[%s]%s %s\n' "$GREEN" "$(date +%H:%M:%S)" "$RESET" "$*"; }
warn(){ printf '%sПРЕДУПРЕЖДЕНИЕ:%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die(){ printf '%sОШИБКА:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }
need_root(){ [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Запустите через sudo/root."; }
command_exists(){ command -v "$1" >/dev/null 2>&1; }
ask(){ local prompt="$1" default="${2:-}" value; if [[ -n "$default" ]]; then read -r -p "$prompt [$default]: " value; printf '%s' "${value:-$default}"; else read -r -p "$prompt: " value; printf '%s' "$value"; fi; }
ask_secret(){ local prompt="$1" value; read -r -s -p "$prompt: " value; printf '\n' >&2; printf '%s' "$value"; }
confirm(){ local prompt="$1" reply; read -r -p "$prompt [y/N]: " reply; [[ "$reply" =~ ^[YyДд]$ ]]; }

on_error(){
  local rc=$? line=${BASH_LINENO[0]:-unknown}
  printf '%sСбой на строке %s, код %s.%s\n' "$RED" "$line" "$rc" "$RESET" >&2
  printf 'Проверьте журнал: journalctl -xe --no-pager | tail -100\n' >&2
  exit "$rc"
}
trap on_error ERR

need_root
[[ -r /etc/os-release ]] || die "Не удалось определить ОС."
# shellcheck disable=SC1091
source /etc/os-release
case "${ID:-}" in
  debian|ubuntu) ;;
  *) die "Поддерживаются Debian/Ubuntu. Обнаружено: ${ID:-unknown}." ;;
esac

printf '%s\n' "${BOLD}StarRoad: сайт + TLS + почта + форма + шаблоны 3x-ui${RESET}"
printf '%s\n' "Домен сайта: ${DOMAIN}"
printf '%s\n' "VPN/маскировка: ${VPN_HOST}"
printf '%s\n' "Почтовый узел: ${MAIL_HOST}"
printf '%s\n' "Ожидаемый IPv4: ${EXPECTED_IP}"
printf '%s\n' "Архив сайта: ${SITE_ARCHIVE}"
printf '\n'
[[ -f "$SITE_ARCHIVE" ]] || die "Архив сайта не найден: $SITE_ARCHIVE"

log "Установка базовых пакетов"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y nginx certbot unzip rsync curl jq dnsutils openssl uuid-runtime python3 ca-certificates netcat-openbsd lsof

if ! command_exists docker; then
  log "Установка Docker из репозитория ОС"
  apt-get install -y docker.io
fi
systemctl enable --now docker

if ! docker compose version >/dev/null 2>&1 && ! command_exists docker-compose; then
  apt-get install -y docker-compose-plugin 2>/dev/null || \
  apt-get install -y docker-compose-v2 2>/dev/null || \
  apt-get install -y docker-compose
fi
compose(){
  if docker compose version >/dev/null 2>&1; then docker compose "$@"; else docker-compose "$@"; fi
}

public_a(){ dig +short A "$1" @1.1.1.1 | grep -E '^[0-9]+(\.[0-9]+){3}$' | tail -n1 || true; }
log "Проверка публичных DNS-записей"
for host in "$DOMAIN" "$VPN_HOST" "$MAIL_HOST"; do
  ip="$(public_a "$host")"
  [[ "$ip" == "$EXPECTED_IP" ]] || die "$host сейчас разрешается в '${ip:-ничего}', требуется $EXPECTED_IP. Сначала исправьте DNS Cloudflare."
  printf '  OK %-28s -> %s\n' "$host" "$ip"
done

ptr="$(dig +short -x "$EXPECTED_IP" @1.1.1.1 | sed 's/\.$//' | head -n1 || true)"
if [[ "$ptr" != "$MAIL_HOST" ]]; then
  warn "PTR/rDNS для $EXPECTED_IP сейчас '${ptr:-не задан}'. Закажите у хостера PTR -> $MAIL_HOST до отправки внешней почты."
fi

log "Проверка занятых портов"
if ss -H -ltnp '( sport = :443 )' | grep -q .; then
  owner="$(ss -H -ltnp '( sport = :443 )' || true)"
  if ! grep -qi nginx <<<"$owner"; then
    printf '%s\n' "$owner" >&2
    die "TCP/443 занят не Nginx. Перенесите существующий Xray/VLESS с TCP/443 на локальный порт $VLESS_BACKEND_PORT перед запуском."
  fi
fi
if ss -H -ltnp "( sport = :${VLESS_BACKEND_PORT} )" | grep -q .; then
  warn "TCP/${VLESS_BACKEND_PORT} уже занят. Укажите свободный VLESS_BACKEND_PORT при повторном запуске."
fi
for p in 25 465 587 993; do
  if ss -H -ltnp "( sport = :${p} )" | grep -q .; then
    die "TCP/$p уже занят: $(ss -H -ltnp "( sport = :${p} )")"
  fi
done
if ss -H -lunp '( sport = :443 )' | grep -q .; then
  warn "UDP/443 уже занят. Это допустимо только если там уже нужный Hysteria2 inbound 3x-ui."
fi

backup_dir="/root/starroad-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$backup_dir"
log "Резервное копирование существующей конфигурации в $backup_dir"
[[ -d /etc/nginx ]] && cp -a /etc/nginx "$backup_dir/nginx" || true
[[ -d /etc/x-ui ]] && cp -a /etc/x-ui "$backup_dir/x-ui" || true
[[ -d /usr/local/x-ui ]] && tar -C /usr/local -czf "$backup_dir/usr-local-x-ui.tar.gz" x-ui || true
if command_exists x-ui; then x-ui setting -show true >"$backup_dir/x-ui-settings.txt" 2>&1 || true; fi
ss -lntup >"$backup_dir/listening-ports.txt" || true

release="${SITE_BASE}/releases/$(date +%Y%m%d-%H%M%S)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
log "Распаковка и публикация сайта"
unzip -q "$SITE_ARCHIVE" -d "$tmp"
site_src=""
if [[ -f "$tmp/index.html" ]]; then
  site_src="$tmp"
elif [[ -f "$tmp/starroad_site/index.html" ]]; then
  site_src="$tmp/starroad_site"
else
  candidate="$(find "$tmp" -maxdepth 3 -type f -name index.html -printf '%h\n' | head -n1 || true)"
  [[ -n "$candidate" ]] || die "В архиве не найден index.html."
  site_src="$candidate"
fi
mkdir -p "$release" "$ACME_ROOT"
rsync -a --delete "$site_src/" "$release/"
# Публичный адрес на странице контактов должен совпадать с новым ящиком.
sed -i "s/mailto:altorsidis@gmail\.com/mailto:contact@${DOMAIN}/g; s/>altorsidis@gmail\.com</>contact@${DOMAIN}</g" "$release/contacts.html" || true
find "$release" -type d -exec chmod 0755 {} +
find "$release" -type f -exec chmod 0644 {} +
ln -sfn "$release" "$SITE_CURRENT"
chown -R root:root "$SITE_BASE"

rm -f /etc/nginx/sites-enabled/default
cat > /etc/nginx/conf.d/starroad-global.conf <<'NGINX'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
limit_req_zone $binary_remote_addr zone=starroad_contact:10m rate=6r/m;
NGINX

log "Создание временной HTTP-конфигурации Nginx для ACME"
cat > "$NGINX_SITE" <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN} ${VPN_HOST} ${MAIL_HOST};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_ROOT};
        default_type text/plain;
    }

    root ${SITE_CURRENT};
    index index.html;
    location / { try_files \$uri \$uri/ =404; }
}
NGINX
ln -sfn "$NGINX_SITE" "/etc/nginx/sites-enabled/${DOMAIN}"
nginx -t
systemctl enable --now nginx
systemctl reload nginx

log "Получение сертификатов Let's Encrypt"
certbot certonly --webroot -w "$ACME_ROOT" \
  --cert-name "$DOMAIN" -d "$DOMAIN" -d "$VPN_HOST" \
  --email "$LE_EMAIL" --agree-tos --non-interactive --keep-until-expiring \
  --key-type rsa --rsa-key-size 2048
certbot certonly --webroot -w "$ACME_ROOT" \
  --cert-name "$MAIL_HOST" -d "$MAIL_HOST" \
  --email "$LE_EMAIL" --agree-tos --non-interactive --keep-until-expiring \
  --key-type rsa --rsa-key-size 2048

SITE_CERT="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem"
SITE_KEY="/etc/letsencrypt/live/${DOMAIN}/privkey.pem"
MAIL_CERT="/etc/letsencrypt/live/${MAIL_HOST}/fullchain.pem"
MAIL_KEY="/etc/letsencrypt/live/${MAIL_HOST}/privkey.pem"
[[ -s "$SITE_CERT" && -s "$SITE_KEY" && -s "$MAIL_CERT" && -s "$MAIL_KEY" ]] || die "Сертификаты не найдены после Certbot."

VLESS_UUID="$(uuidgen)"
VLESS_PATH="$(openssl rand -hex 18)"
HY2_AUTH="$(openssl rand -hex 24)"
HY2_OBFS="$(openssl rand -hex 24)"
MAIL_PASSWORD="$(openssl rand -hex 24)"
mkdir -p "$PROFILE_DIR"

log "Настройка постоянной HTTPS-конфигурации Nginx"
cat > "$NGINX_SITE" <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN} ${VPN_HOST} ${MAIL_HOST};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_ROOT};
        default_type text/plain;
    }

    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name ${DOMAIN} ${VPN_HOST};

    ssl_certificate ${SITE_CERT};
    ssl_certificate_key ${SITE_KEY};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:STARROADSSL:20m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    root ${SITE_CURRENT};
    index index.html;
    charset utf-8;
    server_tokens off;
    client_max_body_size 32k;

    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    add_header Permissions-Policy "camera=(), microphone=(), geolocation=()" always;
    add_header Strict-Transport-Security "max-age=31536000" always;

    location = /api/contact {
        limit_req zone=starroad_contact burst=5 nodelay;
        proxy_pass http://127.0.0.1:${CONTACT_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_connect_timeout 5s;
        proxy_read_timeout 40s;
    }

    location = /api/contact/health {
        proxy_pass http://127.0.0.1:${CONTACT_PORT};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
    }

    # VLESS WebSocket endpoint. In 3x-ui the inbound must listen only on
    # 127.0.0.1:${VLESS_BACKEND_PORT}, without TLS, with the same WS path.
    location ^~ /${VLESS_PATH} {
        proxy_pass http://127.0.0.1:${VLESS_BACKEND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 1d;
        proxy_send_timeout 1d;
        proxy_buffering off;
    }

    location ~ /\. { deny all; }

    location ~* \.(?:css|js|mjs|png|jpg|jpeg|gif|webp|svg|ico|woff2|glb)$ {
        expires 30d;
        add_header Cache-Control "public, immutable";
        try_files \$uri =404;
    }

    location ~* \.pdf$ {
        expires 7d;
        add_header Cache-Control "public";
        try_files \$uri =404;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}

# mail.${DOMAIN} is not a webmail UI. HTTPS only confirms the host identity.
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name ${MAIL_HOST};
    ssl_certificate ${MAIL_CERT};
    ssl_certificate_key ${MAIL_KEY};
    ssl_protocols TLSv1.2 TLSv1.3;
    return 200 'StarRoad mail service\n';
    add_header Content-Type text/plain;
}
NGINX
nginx -t
systemctl reload nginx

log "Настройка Docker Mailserver"
mkdir -p "$MAIL_DIR/docker-data/dms/"{mail-data,mail-state,mail-logs,config}
cat > "$MAIL_DIR/compose.yaml" <<YAML
services:
  mailserver:
    image: ${DMS_IMAGE}
    container_name: starroad-mailserver
    hostname: ${MAIL_HOST}
    ports:
      - "25:25"
      - "465:465"
      - "587:587"
      - "993:993"
    environment:
      SSL_TYPE: letsencrypt
      ENABLE_IMAP: "1"
      ENABLE_POP3: "0"
      ENABLE_RSPAMD: "1"
      ENABLE_OPENDKIM: "0"
      ENABLE_OPENDMARC: "0"
      ENABLE_POLICYD_SPF: "0"
      ENABLE_AMAVIS: "0"
      ENABLE_SPAMASSASSIN: "0"
      ENABLE_POSTGREY: "0"
      RSPAMD_GREYLISTING: "1"
      ENABLE_CLAMAV: "0"
      ENABLE_FAIL2BAN: "1"
      MOVE_SPAM_TO_JUNK: "1"
      POSTMASTER_ADDRESS: postmaster@${DOMAIN}
      TZ: Europe/Zurich
    cap_add:
      - NET_ADMIN
    volumes:
      - ./docker-data/dms/mail-data/:/var/mail/
      - ./docker-data/dms/mail-state/:/var/mail-state/
      - ./docker-data/dms/mail-logs/:/var/log/mail/
      - ./docker-data/dms/config/:/tmp/docker-mailserver/
      - /etc/letsencrypt:/etc/letsencrypt:ro
      - /etc/localtime:/etc/localtime:ro
    restart: unless-stopped
    stop_grace_period: 1m
YAML
chmod 0640 "$MAIL_DIR/compose.yaml"
cd "$MAIL_DIR"
compose pull
compose up -d

log "Ожидание запуска почтового контейнера"
for _ in {1..60}; do
  if docker inspect -f '{{.State.Running}}' starroad-mailserver 2>/dev/null | grep -q true; then break; fi
  sleep 2
done
docker inspect -f '{{.State.Running}}' starroad-mailserver 2>/dev/null | grep -q true || die "Почтовый контейнер не запустился."
sleep 8

if ! docker exec starroad-mailserver setup email list 2>/dev/null | grep -Fq "contact@${DOMAIN}"; then
  docker exec starroad-mailserver setup email add "contact@${DOMAIN}" "$MAIL_PASSWORD"
fi
for alias in postmaster abuse dmarc; do
  docker exec starroad-mailserver setup alias add "${alias}@${DOMAIN}" "contact@${DOMAIN}" >/dev/null 2>&1 || true
done
docker exec starroad-mailserver setup config dkim domain "$DOMAIN"
docker restart starroad-mailserver >/dev/null
sleep 8

log "Настройка Telegram для формы"
printf '%s\n' "Создайте бота через @BotFather, затем отправьте ему /start."
TELEGRAM_TOKEN="$(ask_secret 'Токен Telegram-бота')"
[[ "$TELEGRAM_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]] || die "Неверный формат токена Telegram."
bot_info="$(curl -fsS --max-time 15 "https://api.telegram.org/bot${TELEGRAM_TOKEN}/getMe")"
bot_username="$(jq -r '.result.username // empty' <<<"$bot_info")"
[[ -n "$bot_username" ]] || die "Telegram не подтвердил токен."
printf 'Бот: @%s\n' "$bot_username"
read -r -p "Отправьте /start боту @${bot_username}, затем нажмите Enter... " _
updates="$(curl -fsS --max-time 15 "https://api.telegram.org/bot${TELEGRAM_TOKEN}/getUpdates?limit=100")"
TELEGRAM_CHAT_ID="$(jq -r '[.result[] | (.message // .edited_message // empty) | select(.chat.type=="private") | .chat.id] | last // empty' <<<"$updates")"
if [[ ! "$TELEGRAM_CHAT_ID" =~ ^-?[0-9]+$ ]]; then
  TELEGRAM_CHAT_ID="$(ask 'Числовой Telegram chat_id')"
fi
[[ "$TELEGRAM_CHAT_ID" =~ ^-?[0-9]+$ ]] || die "chat_id должен быть числом."

log "Установка API формы обратной связи"
mkdir -p "$CONTACT_DIR"
cat > "$CONTACT_DIR/contact_api.py" <<'PY'
#!/usr/bin/env python3
from __future__ import annotations

import json
import logging
import os
import smtplib
import ssl
import threading
import time
import urllib.request
from collections import defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
from email.message import EmailMessage
from email.utils import parseaddr
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

HOST = os.getenv("CONTACT_HOST", "127.0.0.1")
PORT = int(os.getenv("CONTACT_PORT", "3001"))
TELEGRAM_TOKEN = os.environ["TELEGRAM_BOT_TOKEN"]
TELEGRAM_CHAT_ID = os.environ["TELEGRAM_CHAT_ID"]
SMTP_HOST = os.environ["SMTP_HOST"]
SMTP_PORT = int(os.getenv("SMTP_PORT", "465"))
SMTP_USER = os.environ["SMTP_USER"]
SMTP_PASSWORD = os.environ["SMTP_PASSWORD"]
MAIL_TO = os.getenv("MAIL_TO", SMTP_USER)
ALLOWED_ORIGINS = {x.strip().rstrip("/") for x in os.getenv("ALLOWED_ORIGINS", "").split(",") if x.strip()}
MAX_BODY = 24 * 1024
RATE_COUNT = 5
RATE_WINDOW = 15 * 60

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("starroad-contact")
_attempts: dict[str, deque[float]] = defaultdict(deque)
_lock = threading.Lock()


def clean(value: Any, limit: int) -> str:
    return str(value or "").replace("\x00", "").strip()[:limit]


def allowed(ip: str) -> bool:
    now = time.time()
    with _lock:
        q = _attempts[ip]
        while q and now - q[0] > RATE_WINDOW:
            q.popleft()
        if len(q) >= RATE_COUNT:
            return False
        q.append(now)
        return True


def chunks(text: str, size: int = 3900) -> list[str]:
    out = []
    while len(text) > size:
        cut = text.rfind("\n", 0, size)
        if cut < size // 2:
            cut = size
        out.append(text[:cut])
        text = text[cut:].lstrip("\n")
    if text:
        out.append(text)
    return out


def send_telegram(text: str) -> None:
    url = f"https://api.telegram.org/bot{TELEGRAM_TOKEN}/sendMessage"
    for part in chunks(text):
        req = urllib.request.Request(
            url,
            data=json.dumps({"chat_id": TELEGRAM_CHAT_ID, "text": part}).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=20) as response:
            if response.status != 200:
                raise RuntimeError(f"Telegram HTTP {response.status}")


def reply_email(value: str) -> str | None:
    _, address = parseaddr(value)
    if "@" in address and "\n" not in address and "\r" not in address:
        return address
    return None


def send_email(subject: str, text: str, reply: str) -> None:
    msg = EmailMessage()
    msg["From"] = f"StarRoad Site <{SMTP_USER}>"
    msg["To"] = MAIL_TO
    msg["Subject"] = subject.replace("\n", " ").replace("\r", " ")[:180]
    if address := reply_email(reply):
        msg["Reply-To"] = address
    msg.set_content(text)
    context = ssl.create_default_context()
    with smtplib.SMTP_SSL(SMTP_HOST, SMTP_PORT, context=context, timeout=25) as smtp:
        smtp.login(SMTP_USER, SMTP_PASSWORD)
        smtp.send_message(msg)


class Handler(BaseHTTPRequestHandler):
    server_version = "StarRoadContact/2.0"

    def log_message(self, fmt: str, *args: Any) -> None:
        log.info("%s %s", self.client_address[0], fmt % args)

    def answer(self, status: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path.rstrip("/") == "/api/contact/health":
            self.answer(200, {"ok": True, "service": "starroad-contact"})
        else:
            self.answer(404, {"ok": False, "error": "Not found"})

    def do_POST(self) -> None:
        if self.path.rstrip("/") != "/api/contact":
            self.answer(404, {"ok": False, "error": "Not found"})
            return
        origin = (self.headers.get("Origin") or "").rstrip("/")
        if origin and ALLOWED_ORIGINS and origin not in ALLOWED_ORIGINS:
            self.answer(403, {"ok": False, "error": "Invalid origin"})
            return
        ip = (self.headers.get("X-Real-IP") or self.client_address[0]).strip()
        if not allowed(ip):
            self.answer(429, {"ok": False, "error": "Too many attempts"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_BODY:
            self.answer(413, {"ok": False, "error": "Invalid body size"})
            return
        try:
            data = json.loads(self.rfile.read(length).decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self.answer(400, {"ok": False, "error": "Invalid JSON"})
            return
        if clean(data.get("website"), 200):
            self.answer(200, {"ok": True, "telegramSent": True, "emailSent": True})
            return
        name = clean(data.get("name"), 100)
        reply = clean(data.get("reply"), 200)
        topic = clean(data.get("topic"), 160) or "Сообщение"
        message = clean(data.get("message"), 5000)
        language = clean(data.get("language"), 16)
        page_url = clean(data.get("pageUrl"), 500)
        if not name or not message:
            self.answer(400, {"ok": False, "error": "Name and message required"})
            return
        try:
            started = int(str(data.get("startedAt") or "0"))
        except ValueError:
            started = 0
        age = int(time.time() * 1000) - started
        if not started or age < 1200 or age > 86_400_000:
            self.answer(400, {"ok": False, "error": "Reload and retry"})
            return
        text = "\n".join([
            "Новое сообщение с сайта StarRoad", "",
            f"Имя: {name}",
            f"Контакт для ответа: {reply or 'не указан'}",
            f"Тема: {topic}",
            f"Язык: {language or 'не указан'}",
            f"Страница: {page_url or 'не указана'}", "", message,
        ])
        with ThreadPoolExecutor(max_workers=2) as pool:
            tg = pool.submit(send_telegram, text)
            em = pool.submit(send_email, f"StarRoad — {topic}", text, reply)
            telegram_sent = email_sent = False
            try:
                tg.result(timeout=30); telegram_sent = True
            except Exception as exc:
                log.error("Telegram failed: %s", type(exc).__name__)
            try:
                em.result(timeout=35); email_sent = True
            except Exception as exc:
                log.error("Email failed: %s", type(exc).__name__)
        if not telegram_sent and not email_sent:
            self.answer(502, {"ok": False, "error": "Delivery failed"})
            return
        self.answer(200, {"ok": True, "telegramSent": telegram_sent, "emailSent": email_sent})


if __name__ == "__main__":
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
PY
chmod 0755 "$CONTACT_DIR/contact_api.py"

cat > "$CONTACT_ENV" <<EOF
TELEGRAM_BOT_TOKEN=${TELEGRAM_TOKEN}
TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID}
SMTP_HOST=${MAIL_HOST}
SMTP_PORT=465
SMTP_USER=contact@${DOMAIN}
SMTP_PASSWORD=${MAIL_PASSWORD}
MAIL_TO=contact@${DOMAIN}
ALLOWED_ORIGINS=https://${DOMAIN},https://${VPN_HOST}
CONTACT_HOST=127.0.0.1
CONTACT_PORT=${CONTACT_PORT}
EOF
chmod 0600 "$CONTACT_ENV"

cat > "$CONTACT_SERVICE" <<EOF
[Unit]
Description=StarRoad contact form API
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
User=www-data
Group=www-data
EnvironmentFile=${CONTACT_ENV}
ExecStart=/usr/bin/python3 ${CONTACT_DIR}/contact_api.py
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
MemoryDenyWriteExecute=true
RestrictAddressFamilies=AF_INET AF_INET6

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now starroad-contact
sleep 2
systemctl is-active --quiet starroad-contact || die "starroad-contact не запустился."

log "Генерация шаблонов 3x-ui"
python3 - "$PROFILE_DIR" "$DOMAIN" "$VPN_HOST" "$VLESS_BACKEND_PORT" "$VLESS_PATH" "$VLESS_UUID" "$HY2_AUTH" "$HY2_OBFS" "$SITE_CERT" "$SITE_KEY" <<'PY'
import json, pathlib, sys, urllib.parse
out, domain, host, port, path, uuid, auth, obfs, cert, key = sys.argv[1:]
out = pathlib.Path(out); out.mkdir(parents=True, exist_ok=True)
vless = {
  "tag": "starroad-vless-ws",
  "listen": "127.0.0.1",
  "port": int(port),
  "protocol": "vless",
  "settings": {"clients": [{"id": uuid, "email": "starroad-vless"}], "decryption": "none"},
  "streamSettings": {"method": "websocket", "security": "none", "wsSettings": {"path": f"/{path}"}},
  "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"], "routeOnly": True},
}
hy2 = {
  "tag": "starroad-hy2",
  "listen": "0.0.0.0",
  "port": 443,
  "protocol": "hysteria",
  "settings": {"version": 2, "users": [{"auth": auth, "email": "starroad-hy2"}]},
  "streamSettings": {
    "method": "hysteria",
    "security": "tls",
    "tlsSettings": {
      "alpn": ["h3"], "minVersion": "1.3", "maxVersion": "1.3",
      "certificates": [{"certificateFile": cert, "keyFile": key}],
    },
    "hysteriaSettings": {
      "version": 2,
      "udpIdleTimeout": 60,
      "masquerade": {
        "type": "proxy",
        "url": f"https://{domain}/",
        "rewriteHost": True,
        "insecure": False,
      },
    },
    "finalmask": {"udp": [{"type": "salamander", "settings": {"password": obfs}}]},
  },
}
routing = {
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {"type": "field", "inboundTag": ["api"], "outboundTag": "api"},
      {"type": "field", "ip": ["geoip:private"], "outboundTag": "blocked"},
      {"type": "field", "protocol": ["bittorrent"], "outboundTag": "blocked"},
      {"type": "field", "inboundTag": ["starroad-vless-ws", "starroad-hy2"], "outboundTag": "warp"},
    ],
  }
}
(out / "vless-inbound.json").write_text(json.dumps(vless, ensure_ascii=False, indent=2)+"\n")
(out / "hysteria2-inbound.json").write_text(json.dumps(hy2, ensure_ascii=False, indent=2)+"\n")
(out / "routing-corrected.json").write_text(json.dumps(routing, ensure_ascii=False, indent=2)+"\n")
q = urllib.parse.urlencode({"encryption":"none","security":"tls","sni":host,"type":"ws","host":host,"path":f"/{path}"})
vless_link = f"vless://{uuid}@{host}:443?{q}#StarRoad-VLESS-WS"
q2 = urllib.parse.urlencode({"security":"tls","sni":host,"alpn":"h3","obfs":"salamander","obfs-password":obfs})
hy2_link = f"hysteria2://{urllib.parse.quote(auth, safe='')}@{host}:443/?{q2}#StarRoad-Hysteria2"
(out / "client-links.txt").write_text(vless_link+"\n"+hy2_link+"\n")
PY

# Apply the public certificate to the 3x-ui panel only when the supported CLI is present.
if command_exists x-ui; then
  if confirm "Применить сертификат ${VPN_HOST} к веб-панели 3x-ui"; then
    x-ui cert -webCert "$SITE_CERT" -webCertKey "$SITE_KEY" || warn "3x-ui не принял сертификат через CLI; задайте пути вручную."
    systemctl restart x-ui || true
  fi
fi

cat > /etc/letsencrypt/renewal-hooks/deploy/starroad-services.sh <<EOF
#!/usr/bin/env bash
set -e
systemctl reload nginx || true
systemctl restart starroad-contact || true
systemctl restart x-ui || true
cd ${MAIL_DIR} && $(docker compose version >/dev/null 2>&1 && printf 'docker compose' || printf 'docker-compose') restart mailserver || true
EOF
chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/starroad-services.sh

# Open only the required ports when UFW is already active. Never enable it automatically.
if command_exists ufw && ufw status | grep -q '^Status: active'; then
  for rule in '80/tcp' '443/tcp' '443/udp' '25/tcp' '465/tcp' '587/tcp' '993/tcp'; do ufw allow "$rule" >/dev/null; done
fi

# DKIM DNS output varies slightly between DMS versions. Find the generated record by content.
dkim_file="$(grep -RIl 'v=DKIM1' "$MAIL_DIR/docker-data/dms/config" 2>/dev/null | head -n1 || true)"
dkim_value=""
if [[ -n "$dkim_file" ]]; then
  dkim_value="$(python3 - "$dkim_file" <<'PY'
import re,sys
s=open(sys.argv[1],encoding='utf-8').read()
parts=re.findall(r'"([^"]+)"',s)
print(''.join(parts) if parts else s.strip())
PY
)"
fi

cat > "$SECRETS_FILE" <<EOF
STARROAD INSTALLATION SECRETS — chmod 600
Generated: $(date -Is)

Mailbox: contact@${DOMAIN}
Mailbox password: ${MAIL_PASSWORD}
IMAP: ${MAIL_HOST}:993, SSL/TLS
SMTP submission: ${MAIL_HOST}:465, SSL/TLS
Alternative SMTP: ${MAIL_HOST}:587, STARTTLS

VLESS UUID: ${VLESS_UUID}
VLESS WS path: /${VLESS_PATH}
VLESS backend: 127.0.0.1:${VLESS_BACKEND_PORT}
Hysteria2 auth: ${HY2_AUTH}
Hysteria2 Salamander password: ${HY2_OBFS}
TLS certificate: ${SITE_CERT}
TLS private key: ${SITE_KEY}

3x-ui templates: ${PROFILE_DIR}
Telegram bot: @${bot_username}
Telegram chat_id: ${TELEGRAM_CHAT_ID}
EOF
chmod 0600 "$SECRETS_FILE"

cat > /root/starroad-dns-after-install.txt <<EOF
Cloudflare DNS records for ${DOMAIN}

A     @                  ${EXPECTED_IP}                  DNS only
A     sub                ${EXPECTED_IP}                  DNS only
A     mail               ${EXPECTED_IP}                  DNS only
MX    @                  10 ${MAIL_HOST}                 DNS only
TXT   @                  v=spf1 mx -all
TXT   _dmarc             v=DMARC1; p=none; sp=none; adkim=r; aspf=r; rua=mailto:dmarc@${DOMAIN}; fo=1
TXT   mail._domainkey    ${dkim_value:-<copy generated DKIM value from $dkim_file>}

Provider control panel (not Cloudflare):
PTR/rDNS ${EXPECTED_IP} -> ${MAIL_HOST}
EOF
chmod 0600 /root/starroad-dns-after-install.txt

log "Финальные проверки"
nginx -t
curl -fsS --max-time 15 "https://${DOMAIN}/" >/dev/null
curl -fsS --max-time 15 "https://${DOMAIN}/api/contact/health" | jq .
openssl s_client -connect "${MAIL_HOST}:993" -servername "$MAIL_HOST" </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates

started_at="$(( $(date +%s) * 1000 - 5000 ))"
test_result="$(curl -fsS --max-time 45 -H 'Content-Type: application/json' \
  -X POST "https://${DOMAIN}/api/contact" \
  --data "{\"name\":\"Проверка установки\",\"reply\":\"contact@${DOMAIN}\",\"topic\":\"Тест формы\",\"message\":\"StarRoad contact API работает.\",\"website\":\"\",\"startedAt\":\"${started_at}\",\"language\":\"ru\",\"pageUrl\":\"https://${DOMAIN}/contacts.html\"}")"
printf 'Contact API: %s\n' "$test_result"

printf '\n%sУстановка базовой инфраструктуры завершена.%s\n' "$BOLD" "$RESET"
printf 'Сайт: https://%s\n' "$DOMAIN"
printf 'Маскирующий сайт: https://%s\n' "$VPN_HOST"
printf 'Почта: contact@%s\n' "$DOMAIN"
printf 'Секреты: %s\n' "$SECRETS_FILE"
printf 'Шаблоны 3x-ui: %s\n' "$PROFILE_DIR"
printf 'DNS после установки: /root/starroad-dns-after-install.txt\n'
printf '\nТеперь импортируйте/создайте два inbound в 3x-ui из JSON-файлов и замените routing на routing-corrected.json.\n'
printf 'После добавления Hysteria2 проверьте, что UDP/443 слушает xray: ss -lunp | grep :443\n'
printf 'После добавления VLESS проверьте локальный backend: ss -ltnp | grep :%s\n' "$VLESS_BACKEND_PORT"
printf '\nВажно: замените опубликованный ранее WARP secretKey через повторную настройку WARP в 3x-ui.\n'
