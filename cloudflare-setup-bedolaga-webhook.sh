#!/usr/bin/env bash
set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()  { echo -e "${GREEN}[+]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[x]${NC} $1"; exit 1; }

echo "=================================================="
echo " Cloudflare — ТОЛЬКО webhook-домен Bedolaga (bot.domain)"
echo "=================================================="
echo

command -v jq >/dev/null 2>&1 || { apt-get install -y jq >/dev/null 2>&1 || error "Установи jq вручную"; }

read -rsp "Cloudflare API Token: " CF_TOKEN
echo
[ -z "$CF_TOKEN" ] && error "Токен обязателен"

read -rp "Корневой домен (например pyiron.top): " ROOT_DOMAIN
[ -z "$ROOT_DOMAIN" ] && error "Домен обязателен"

ZONE_RESP=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones?name=${ROOT_DOMAIN}" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json")
ZONE_ID=$(echo "$ZONE_RESP" | jq -r '.result[0].id')
[ -z "$ZONE_ID" ] || [ "$ZONE_ID" == "null" ] && error "Зона не найдена"
info "Zone ID: ${ZONE_ID}"

read -rp "Домен вебхука (например bot.${ROOT_DOMAIN}): " HOOK_DOMAIN
[ -z "$HOOK_DOMAIN" ] && error "Домен обязателен"

read -rp "IP сервера, где реально стоит бот (сервер 2): " SERVER_IP
[ -z "$SERVER_IP" ] && error "IP обязателен"

# ---------- чиним дубликат DNS: находим ВСЕ A-записи с этим именем ----------
info "Ищу существующие DNS-записи для ${HOOK_DOMAIN}..."
EXISTING=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?type=A&name=${HOOK_DOMAIN}" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json")

COUNT=$(echo "$EXISTING" | jq '.result | length')
info "Найдено записей: ${COUNT}"

if [ "$COUNT" -gt 1 ]; then
  warn "Обнаружен дубликат! Удаляю ВСЕ существующие записи ${HOOK_DOMAIN} и создаю одну верную."
  echo "$EXISTING" | jq -r '.result[].id' | while read -r RID; do
    curl -s -X DELETE "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${RID}" \
      -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" > /dev/null
    info "Удалена запись ID ${RID}"
  done
  curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
    --data "{\"type\":\"A\",\"name\":\"${HOOK_DOMAIN}\",\"content\":\"${SERVER_IP}\",\"ttl\":1,\"proxied\":true}" > /dev/null
  info "Создана единственная верная запись: ${HOOK_DOMAIN} -> ${SERVER_IP}"
elif [ "$COUNT" -eq 1 ]; then
  RID=$(echo "$EXISTING" | jq -r '.result[0].id')
  CURRENT_IP=$(echo "$EXISTING" | jq -r '.result[0].content')
  if [ "$CURRENT_IP" != "$SERVER_IP" ]; then
    info "Обновляю запись: ${CURRENT_IP} -> ${SERVER_IP}"
    curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${RID}" \
      -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
      --data "{\"type\":\"A\",\"name\":\"${HOOK_DOMAIN}\",\"content\":\"${SERVER_IP}\",\"ttl\":1,\"proxied\":true}" > /dev/null
  else
    info "Запись уже указывает на правильный IP, всё ок"
  fi
else
  info "Записи нет, создаю новую"
  curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
    --data "{\"type\":\"A\",\"name\":\"${HOOK_DOMAIN}\",\"content\":\"${SERVER_IP}\",\"ttl\":1,\"proxied\":true}" > /dev/null
fi

# ---------- Rate limit БЕЗ challenge, только throttle/block, разрешаем POST ----------
info "Настраиваю Rate Limiting для вебхука (без challenge, чтобы не резать Telegram/платёжки)..."

RULESET_RESP=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets/phases/http_ratelimit/entrypoint" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json")
RULESET_ID=$(echo "$RULESET_RESP" | jq -r '.result.id // empty')

WEBHOOK_RULE_JSON=$(cat << EOF
{
  "description": "Webhook rate limit (no challenge)",
  "expression": "(http.host eq \"${HOOK_DOMAIN}\")",
  "action": "block",
  "ratelimit": {
    "characteristics": ["ip.src"],
    "period": 60,
    "requests_per_period": 300,
    "mitigation_timeout": 60
  }
}
EOF
)

if [ -z "$RULESET_ID" ] || [ "$RULESET_ID" == "null" ]; then
  CREATE_RESP=$(curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
    --data "{\"name\":\"Bedolaga webhook protection\",\"kind\":\"zone\",\"phase\":\"http_ratelimit\",\"rules\":[${WEBHOOK_RULE_JSON}]}")
  RULESET_ID=$(echo "$CREATE_RESP" | jq -r '.result.id')
  info "Ruleset создан: ${RULESET_ID}"
else
  curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets/${RULESET_ID}/rules" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
    --data "$WEBHOOK_RULE_JSON" > /dev/null
  info "Правило добавлено в существующий ruleset"
fi

# ---------- Configuration Rule: выключаем challenge/BIC именно для этого хоста ----------
info "Отключаю Browser Integrity Check и снижаю Security Level ТОЛЬКО для ${HOOK_DOMAIN}..."

CFG_RULESET_RESP=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets/phases/http_config_settings/entrypoint" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json")
CFG_RULESET_ID=$(echo "$CFG_RULESET_RESP" | jq -r '.result.id // empty')

CFG_RULE_JSON=$(cat << EOF
{
  "description": "Webhook - disable BIC and security level",
  "expression": "(http.host eq \"${HOOK_DOMAIN}\")",
  "action": "set_config",
  "action_parameters": {
    "bic": false,
    "security_level": "essentially_off",
    "disable_apps": true
  }
}
EOF
)

if [ -z "$CFG_RULESET_ID" ] || [ "$CFG_RULESET_ID" == "null" ]; then
  curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
    --data "{\"name\":\"Webhook config override\",\"kind\":\"zone\",\"phase\":\"http_config_settings\",\"rules\":[${CFG_RULE_JSON}]}" > /dev/null
  info "Configuration Rule создан"
else
  curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets/${CFG_RULESET_ID}/rules" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
    --data "$CFG_RULE_JSON" > /dev/null
  info "Configuration Rule добавлен в существующий ruleset"
fi

echo
echo "=================================================="
echo " Готово!"
echo " ${HOOK_DOMAIN} -> ${SERVER_IP} (единственная запись, proxied)"
echo " Rate limit: 300 запросов/мин с одного IP -> block на 60 сек (без challenge)"
echo " Security Level для этого домена снижен, Browser Integrity Check выключен"
echo "=================================================="
warn "SSL/TLS Full(strict) и Always HTTPS уже включены общим скриптом remnawave — если этот домен в той же зоне, отдельно включать не нужно"
warn "Обязательно проверь на стороне бота: проверка HMAC/подписи вебхука включена (secret из .env) — это твоя реальная защита от подделки запросов, Cloudflare тут не спасёт"