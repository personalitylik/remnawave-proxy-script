#!/usr/bin/env bash
set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()  { echo -e "${GREEN}[+]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[x]${NC} $1"; exit 1; }

echo "=================================================="
echo " Remnawave Reverse Proxy Installer (Caddy + защита)"
echo "=================================================="
echo

# ---------- проверки окружения ----------
command -v docker >/dev/null 2>&1 || error "Docker не установлен. Установи: curl -fsSL https://get.docker.com | sh"

if ! docker network ls --format '{{.Name}}' | grep -qx 'remnawave-network'; then
  error "Сеть remnawave-network не найдена. Сначала установи Remnawave Panel: https://docs.rw/install/remnawave-panel"
fi

if ! docker ps --format '{{.Names}}' | grep -qx 'remnawave'; then
  warn "Контейнер 'remnawave' не запущен. Убедись, что панель установлена и работает, прежде чем продолжать."
fi

# ---------- ввод данных ----------
read -rp "Домен панели (например panel.example.com, БЕЗ https://): " PANEL_DOMAIN
[ -z "$PANEL_DOMAIN" ] && error "Домен панели обязателен"

read -rp "Используешь @remnawave/subscription-page? [y/N]: " USE_SUB
USE_SUB=${USE_SUB,,}

if [[ "$USE_SUB" == "y" ]]; then
  read -rp "Домен страницы подписки (например sub.example.com): " SUB_DOMAIN
  [ -z "$SUB_DOMAIN" ] && error "Домен подписки обязателен"
  if ! docker ps --format '{{.Names}}' | grep -qx 'remnawave-subscription-page'; then
    warn "Контейнер 'remnawave-subscription-page' не найден среди запущенных."
    warn "Этот скрипт НЕ создаёт subscription-page заново — установи отдельно, если ещё не сделал:"
    warn "https://docs.rw/install/subscription-page/bundled"
    read -rp "Продолжить всё равно? [y/N]: " CONT
    [[ "${CONT,,}" != "y" ]] && error "Прервано пользователем"
  fi
fi

echo
echo "Режим доступа к панели:"
echo "  1) Чистый URL (panel.example.com), без приставки в адресе   [по умолчанию]"
echo "  2) URL со скрытым секретным путём (panel.example.com/секрет)"
read -rp "Вариант [1/2, Enter = 1]: " SEC_MODE
SEC_MODE=${SEC_MODE:-1}

echo
echo "Доступ к /api/* (нужен открытым, если есть бот/интеграция на другом сервере,"
echo "ходящая по обычному Bearer-токену Remnawave, а не через Caddy-логин):"
echo "  1) /api/* открыт наружу, но сама Remnawave всё равно требует валидный токен  [для ботов/интеграций]"
echo "  2) /api/* тоже закрыт Caddy-логином (для интеграций придётся выпускать X-Api-Key в Auth Portal)"
read -rp "Вариант [1/2, Enter = 1]: " API_MODE
API_MODE=${API_MODE:-1}

echo
echo "Отключить обязательную MFA (двухфакторку) на входном экране Caddy?"
read -rp "[y/N, Enter = нет, оставить MFA]: " DISABLE_MFA
DISABLE_MFA=${DISABLE_MFA,,}

echo
echo "Сейчас нужны логин/пароль для ВХОДНОГО ЭКРАНА CADDY."
echo "(Это НЕ логин/пароль от самой Remnawave-панели — это отдельный, дополнительный"
echo " слой защиты, который стоит ПЕРЕД панелью. Логин от самой Remnawave ты создаёшь"
echo " отдельно при первом заходе в саму панель.)"
echo

read -rp "Логин для входного экрана Caddy [admin]: " AUTHP_USER
AUTHP_USER=${AUTHP_USER:-admin}

read -rp "Email для входного экрана Caddy (реальный не нужен) [admin@${PANEL_DOMAIN}]: " AUTHP_EMAIL
AUTHP_EMAIL=${AUTHP_EMAIL:-admin@${PANEL_DOMAIN}}

while true; do
  read -rsp "Пароль для входного экрана Caddy (мин. 12 символов, без кавычек/#/двоеточий): " AUTHP_PASS
  echo
  read -rsp "Повтори пароль: " AUTHP_PASS2
  echo
  if [ "$AUTHP_PASS" != "$AUTHP_PASS2" ]; then
    warn "Пароли не совпадают, попробуй ещё раз"; continue
  fi
  if [ ${#AUTHP_PASS} -lt 12 ]; then
    warn "Слишком короткий пароль, попробуй ещё раз"; continue
  fi
  break
done

if [[ "$SEC_MODE" == "2" ]]; then
  read -rp "Придумай секретный путь логина (например x7k2vQ9mZpL): " LOGIN_ROUTE
  [ -z "$LOGIN_ROUTE" ] && error "Секретный путь обязателен для этого режима"
fi

# ---------- выбор реального файла Caddyfile ----------
# ВНИМАНИЕ: в репозитории remnawave/caddy-with-auth названия файлов для
# custom-webpath пресетов НЕ совпадают с их реальным содержимым (проверено вручную).
BASE_URL="https://raw.githubusercontent.com/remnawave/caddy-with-auth/refs/heads/main/examples"

if [[ "$SEC_MODE" == "2" ]]; then
  if [[ "$API_MODE" == "1" ]]; then
    # содержимое: ВЕСЬ /api/* открыт (несмотря на название файла)
    CADDYFILE_URL="$BASE_URL/custom-webpath-with-auth-with-opened-api-sub/Caddyfile"
  else
    CADDYFILE_URL="$BASE_URL/custom-webpath-with-auth-and-protected-api-route/Caddyfile"
  fi
else
  if [[ "$API_MODE" == "1" ]]; then
    CADDYFILE_URL="$BASE_URL/minimal-security-setup-with-mfa-with-api-without-auth/Caddyfile"
  else
    CADDYFILE_URL="$BASE_URL/minimal-security-setup-with-mfa/Caddyfile"
  fi
fi

# ---------- создание файлов ----------
CADDY_DIR="/opt/remnawave/caddy"
mkdir -p "$CADDY_DIR"

if [ -f "$CADDY_DIR/Caddyfile" ]; then
  BACKUP="$CADDY_DIR/Caddyfile.bak.$(date +%s)"
  warn "Найден существующий Caddyfile, делаю бэкап: $BACKUP"
  cp "$CADDY_DIR/Caddyfile" "$BACKUP"
fi

info "Скачиваю Caddyfile..."
curl -fsSL -o "$CADDY_DIR/Caddyfile" "$CADDYFILE_URL"

if [[ "$DISABLE_MFA" == "y" ]]; then
  info "Отключаю обязательную MFA"
  sed -i '/require mfa/d' "$CADDY_DIR/Caddyfile"
fi

info "Добавляю security headers в блок панели..."
# Вставляем header{} сразу после открывающей строки "https://{$REMNAWAVE_PANEL_DOMAIN} {"
python3 - << PYEOF
import re

path = "$CADDY_DIR/Caddyfile"
with open(path) as f:
    content = f.read()

header_block = '''\thead er_placeholder'''

headers = '''
\theader {
\t\tX-Content-Type-Options "nosniff"
\t\tX-Frame-Options "DENY"
\t\tReferrer-Policy "no-referrer-when-downgrade"
\t\t-Server
\t}
'''.replace("head er_placeholder", "").rstrip("\n") + "\n"

pattern = re.compile(r'(https://\{?\$?REMNAWAVE_PANEL_DOMAIN\}?\s*\{\n)')
match = pattern.search(content)
if match:
    insert_pos = match.end()
    content = content[:insert_pos] + headers + content[insert_pos:]
    with open(path, "w") as f:
        f.write(content)
    print("OK: headers inserted")
else:
    print("WARN: panel block not found by regex, headers NOT inserted automatically")
PYEOF

if [[ "$USE_SUB" == "y" ]]; then
  info "Добавляю блок для $SUB_DOMAIN"
  cat >> "$CADDY_DIR/Caddyfile" << CFEOF

https://${SUB_DOMAIN} {
    encode gzip
    header {
        X-Content-Type-Options "nosniff"
        X-Frame-Options "DENY"
        Referrer-Policy "no-referrer-when-downgrade"
        -Server
    }
    reverse_proxy * http://remnawave-subscription-page:3010
}
CFEOF
fi

info "Создаю docker-compose.yml"
{
  echo "services:"
  echo "    remnawave-caddy:"
  echo "        image: remnawave/caddy-with-auth:latest"
  echo "        container_name: 'remnawave-caddy'"
  echo "        hostname: remnawave-caddy"
  echo "        restart: always"
  echo "        environment:"
  echo "            - AUTH_TOKEN_LIFETIME=3600"
  echo "            - REMNAWAVE_PANEL_DOMAIN=${PANEL_DOMAIN}"
  if [[ "$SEC_MODE" == "2" ]]; then
    echo "            - REMNAWAVE_CUSTOM_LOGIN_ROUTE=${LOGIN_ROUTE}"
  fi
  echo "            - AUTHP_ADMIN_USER=${AUTHP_USER}"
  echo "            - AUTHP_ADMIN_EMAIL=${AUTHP_EMAIL}"
  echo "            - AUTHP_ADMIN_SECRET=${AUTHP_PASS}"
  echo "        ports:"
  echo "            - '0.0.0.0:443:443'"
  echo "        networks:"
  echo "            - remnawave-network"
  echo "        volumes:"
  echo "            - ./Caddyfile:/etc/caddy/Caddyfile"
  echo "            - remnawave-caddy-ssl-data:/data"
  echo
  echo "networks:"
  echo "    remnawave-network:"
  echo "        name: remnawave-network"
  echo "        driver: bridge"
  echo "        external: true"
  echo
  echo "volumes:"
  echo "    remnawave-caddy-ssl-data:"
  echo "        driver: local"
  echo "        external: false"
  echo "        name: remnawave-caddy-ssl-data"
} > "$CADDY_DIR/docker-compose.yml"

# ---------- запуск ----------
info "Запускаю Caddy..."
cd "$CADDY_DIR"
docker compose up -d

echo
echo "=================================================="
echo " Готово!"
if [[ "$SEC_MODE" == "2" ]]; then
  echo " Панель:   https://${PANEL_DOMAIN}/${LOGIN_ROUTE}"
else
  echo " Панель:   https://${PANEL_DOMAIN}"
fi
[[ "$USE_SUB" == "y" ]] && echo " Подписка: https://${SUB_DOMAIN}"
echo "=================================================="
echo
warn "Проверь: DNS-записи доменов указывают на этот сервер, порты 80/443 открыты."
warn "Для реальной L7 DDoS-защиты запусти firewall-hardening.sh и настрой Cloudflare (см. README)."
warn "На первом заходе тебя попросят настроить MFA (если не отключал) — это отдельная штука от логина Caddy."

# ---------- проверка ----------
sleep 3
info "Проверяю доступность..."
if [[ "$SEC_MODE" == "2" ]]; then
  curl -sI "https://${PANEL_DOMAIN}/${LOGIN_ROUTE}" -o /dev/null -w "  Панель: HTTP %{http_code}\n" || warn "Не удалось проверить панель (DNS ещё не обновился?)"
else
  curl -sI "https://${PANEL_DOMAIN}/" -o /dev/null -w "  Панель: HTTP %{http_code}\n" || warn "Не удалось проверить панель (DNS ещё не обновился?)"
fi
[[ "$USE_SUB" == "y" ]] && { curl -sI "https://${SUB_DOMAIN}/" -o /dev/null -w "  Подписка: HTTP %{http_code}\n" || warn "Не удалось проверить подписку"; }