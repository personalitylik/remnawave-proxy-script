#!/usr/bin/env bash
set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()  { echo -e "${GREEN}[+]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[x]${NC} $1"; exit 1; }

echo "=================================================="
echo " Bedolaga — Reverse Proxy Installer (Caddy)"
echo " Сайт (кабинет) + Вебхук (Telegram/платёжки)"
echo "=================================================="
echo

# ---------- проверки окружения ----------
command -v docker >/dev/null 2>&1 || error "Docker не установлен. Установи: curl -fsSL https://get.docker.com | sh"

echo "Ищу сети ботов в Docker..."
docker network ls --format '  - {{.Name}}' | grep -i bot || warn "Сетей с 'bot' в названии не найдено"
echo

read -rp "Имя Docker-сети бота (точное, см. список выше): " BOT_NETWORK_NAME
[ -z "$BOT_NETWORK_NAME" ] && error "Имя сети обязательно"

if ! docker network ls --format '{{.Name}}' | grep -qx "$BOT_NETWORK_NAME"; then
  warn "Сеть '$BOT_NETWORK_NAME' не найдена среди существующих docker-сетей."
  read -rp "Продолжить всё равно? [y/N]: " CONT
  [[ "${CONT,,}" != "y" ]] && error "Прервано пользователем"
fi

read -rp "Имя контейнера бота [remnawave_bot]: " BOT_CONTAINER
BOT_CONTAINER=${BOT_CONTAINER:-remnawave_bot}

read -rp "Порт бэкенда бота (API/вебхуки) [8080]: " BOT_PORT
BOT_PORT=${BOT_PORT:-8080}

# ---------- сайт ----------
echo
read -rp "Ставим сайт (кабинет)? [Y/n]: " USE_SITE
USE_SITE=${USE_SITE:-y}
USE_SITE=${USE_SITE,,}

if [[ "$USE_SITE" == "y" ]]; then
  read -rp "Домен сайта (например web.pyiron.top, БЕЗ https://): " WEB_DOMAIN
  [ -z "$WEB_DOMAIN" ] && error "Домен сайта обязателен"

  echo
  echo "Способ раздачи фронтенда кабинета:"
  echo "  1) Через готовый контейнер cabinet-frontend (образ ghcr.io/bedolaga-dev/bedolaga-cabinet)  [по умолчанию]"
  echo "  2) Статика напрямую из папки на диске"
  read -rp "Вариант [1/2, Enter = 1]: " FRONTEND_MODE
  FRONTEND_MODE=${FRONTEND_MODE:-1}

  if [[ "$FRONTEND_MODE" == "2" ]]; then
    read -rp "Путь к собранной статике фронта на диске [/opt/cabinet/cabinet-dist]: " STATIC_PATH
    STATIC_PATH=${STATIC_PATH:-/opt/cabinet/cabinet-dist}
    if [ ! -d "$STATIC_PATH" ]; then
      warn "Папка $STATIC_PATH не найдена. Создаю пустую — положи туда собранный фронт перед запуском."
      mkdir -p "$STATIC_PATH"
    fi
  fi
fi

# ---------- вебхук ----------
echo
read -rp "Ставим вебхук (Telegram/Remnawave/платёжки)? [Y/n]: " USE_HOOK
USE_HOOK=${USE_HOOK:-y}
USE_HOOK=${USE_HOOK,,}

if [[ "$USE_HOOK" == "y" ]]; then
  read -rp "Домен вебхука (например bot.pyiron.top): " HOOK_DOMAIN
  [ -z "$HOOK_DOMAIN" ] && error "Домен вебхука обязателен"

  echo
  echo "Проверь пути вебхуков в .env бота (обычно что-то из этого списка):"
  echo "  /webhook              — Telegram"
  echo "  /remnawave-webhook    — Remnawave"
  echo "  /yookassa-webhook     — YooKassa"
  echo "  /cryptobot-webhook    — CryptoBot"
  echo "  /heleket-webhook      — Heleket"
  echo "  /tribute-webhook      — Tribute"
  echo
  read -rp "Проксировать ВСЁ на этом домене на бот (один порт/приложение)? [Y/n]: " ALL_TO_BOT
  ALL_TO_BOT=${ALL_TO_BOT:-y}
  ALL_TO_BOT=${ALL_TO_BOT,,}
fi

if [[ "$USE_SITE" != "y" && "$USE_HOOK" != "y" ]]; then
  error "Не выбрано ничего — нечего устанавливать"
fi

# ---------- создание файлов ----------
CABINET_DIR="/opt/cabinet"
mkdir -p "$CABINET_DIR"

if [ -f "$CABINET_DIR/Caddyfile" ]; then
  BACKUP="$CABINET_DIR/Caddyfile.bak.$(date +%s)"
  warn "Найден существующий Caddyfile, делаю бэкап: $BACKUP"
  cp "$CABINET_DIR/Caddyfile" "$BACKUP"
fi

info "Создаю Caddyfile..."
> "$CABINET_DIR/Caddyfile"

if [[ "$USE_SITE" == "y" ]]; then
  if [[ "$FRONTEND_MODE" == "1" ]]; then
    cat >> "$CABINET_DIR/Caddyfile" << EOF
https://${WEB_DOMAIN} {
    encode gzip zstd

    header {
        X-Content-Type-Options "nosniff"
        X-Frame-Options "DENY"
        Referrer-Policy "no-referrer-when-downgrade"
        -Server
    }

    handle /api/* {
        uri strip_prefix /api
        reverse_proxy ${BOT_CONTAINER}:${BOT_PORT}
    }

    handle {
        reverse_proxy cabinet_frontend:80
    }
}
EOF
  else
    cat >> "$CABINET_DIR/Caddyfile" << EOF
https://${WEB_DOMAIN} {
    encode gzip zstd

    header {
        X-Content-Type-Options "nosniff"
        X-Frame-Options "DENY"
        Referrer-Policy "no-referrer-when-downgrade"
        -Server
    }

    handle /api/* {
        uri strip_prefix /api
        reverse_proxy ${BOT_CONTAINER}:${BOT_PORT}
    }

    handle {
        root * /srv/cabinet
        try_files {path} /index.html
        file_server

        @static path *.js *.css *.woff *.woff2 *.ttf *.ico *.png *.jpg *.jpeg *.svg *.webp *.gif
        header @static Cache-Control "public, max-age=31536000, immutable"

        @html path *.html /
        header @html Cache-Control "no-cache, must-revalidate"
    }
}
EOF
  fi
fi

if [[ "$USE_HOOK" == "y" ]]; then
  if [[ "$ALL_TO_BOT" == "y" ]]; then
    cat >> "$CABINET_DIR/Caddyfile" << EOF

# --- Webhook endpoint: Telegram / Remnawave / payment providers ---
# ВАЖНО: без challenge/captcha на этот домен — иначе Telegram и платёжки будут получать 403
https://${HOOK_DOMAIN} {
    request_body {
        max_size 1MB
    }

    header {
        -Server
    }

    reverse_proxy ${BOT_CONTAINER}:${BOT_PORT}
}
EOF
  else
    cat >> "$CABINET_DIR/Caddyfile" << EOF

# --- Webhook endpoint: Telegram / Remnawave / payment providers ---
https://${HOOK_DOMAIN} {
    request_body {
        max_size 1MB
    }

    header {
        -Server
    }

    @allowed_hooks path /webhook /remnawave-webhook /yookassa-webhook /cryptobot-webhook /heleket-webhook /tribute-webhook
    handle @allowed_hooks {
        reverse_proxy ${BOT_CONTAINER}:${BOT_PORT}
    }

    handle {
        respond 404
    }
}
EOF
  fi
fi

info "Создаю docker-compose.yml..."

{
  echo "services:"
  echo "    caddy:"
  echo "        image: caddy:2-alpine"
  echo "        container_name: cabinet-caddy"
  echo "        restart: unless-stopped"
  echo "        ports:"
  echo "            - '0.0.0.0:443:443'"
  echo "            - '0.0.0.0:80:80'"
  echo "        volumes:"
  echo "            - ./Caddyfile:/etc/caddy/Caddyfile"
  if [[ "$USE_SITE" == "y" && "$FRONTEND_MODE" == "2" ]]; then
    echo "            - ${STATIC_PATH}:/srv/cabinet"
  fi
  echo "            - caddy_data:/data"
  echo "            - caddy_config:/config"
  echo "        networks:"
  echo "            - bot_network"
  echo
  if [[ "$USE_SITE" == "y" && "$FRONTEND_MODE" == "1" ]]; then
    echo "    cabinet-frontend:"
    echo "        image: ghcr.io/bedolaga-dev/bedolaga-cabinet:latest"
    echo "        container_name: cabinet_frontend"
    echo "        restart: unless-stopped"
    echo "        networks:"
    echo "            - bot_network"
    echo
  fi
  echo "networks:"
  echo "    bot_network:"
  echo "        external: true"
  echo "        name: ${BOT_NETWORK_NAME}"
  echo
  echo "volumes:"
  echo "    caddy_data:"
  echo "    caddy_config:"
} > "$CABINET_DIR/docker-compose.yml"

# ---------- запуск ----------
info "Запускаю Caddy..."
cd "$CABINET_DIR"
docker compose up -d

echo
echo "=================================================="
echo " Готово!"
[[ "$USE_SITE" == "y" ]] && echo " Сайт:    https://${WEB_DOMAIN}"
[[ "$USE_HOOK" == "y" ]] && echo " Вебхук:  https://${HOOK_DOMAIN}"
echo "=================================================="
echo
warn "Проверь: DNS-записи доменов указывают на этот сервер, порты 80/443 открыты."
warn "На bot-домен НЕ ставь Cloudflare Under Attack Mode / JS Challenge — сломает Telegram и платёжки."
warn "Проверь, что DNS-запись вебхук-домена одна (без дублей на разные IP) — если было ранее, удали лишнюю в Cloudflare."

# ---------- проверка ----------
sleep 3
info "Проверяю доступность..."
if [[ "$USE_SITE" == "y" ]]; then
  curl -sI "https://${WEB_DOMAIN}/" -o /dev/null -w "  Сайт (главная): HTTP %{http_code}\n" || warn "Не удалось проверить сайт (DNS ещё не обновился?)"
  curl -s "https://${WEB_DOMAIN}/api/health" -o /dev/null -w "  Сайт /api/health: HTTP %{http_code}\n" || warn "Не удалось проверить /api/health"
fi
if [[ "$USE_HOOK" == "y" ]]; then
  curl -sI "https://${HOOK_DOMAIN}/" -o /dev/null -w "  Вебхук (корень): HTTP %{http_code}\n" || warn "Не удалось проверить вебхук-домен"
fi