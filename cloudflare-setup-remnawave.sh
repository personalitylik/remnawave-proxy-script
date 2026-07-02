#!/usr/bin/env bash
set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()  { echo -e "${GREEN}[+]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[x]${NC} $1"; exit 1; }

echo "=================================================="
echo " Cloudflare Protection — ТОЛЬКО Remnawave (panel + sub)"
echo "=================================================="
echo

command -v curl >/dev/null 2>&1 || error "curl не установлен"
command -v jq >/dev/null 2>&1 || { warn "jq не найден, ставлю..."; apt-get install -y jq >/dev/null 2>&1 || error "Не удалось установить jq, поставь вручную: apt install jq"; }

echo "Токен создаётся тут: dash.cloudflare.com -> My Profile -> API Tokens -> Create Token"
echo "Custom token с правами: Zone:DNS:Edit, Zone:Zone Settings:Edit, Zone:WAF:Edit, на конкретную зону."
echo
read -rsp "Вставь Cloudflare API Token: " CF_TOKEN
echo
[ -z "$CF_TOKEN" ] && error "Токен обязателен"

read -rp "Корневой домен (например pyiron.top, БЕЗ www): " ROOT_DOMAIN
[ -z "$ROOT_DOMAIN" ] && error "Домен обязателен"

# ---------- проверка токена и получение Zone ID ----------
info "Проверяю токен и ищу зону..."
ZONE_RESP=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones?name=${ROOT_DOMAIN}" \
  -H "Authorization: Bearer ${CF_TOKEN}" \
  -H "Content-Type: application/json")

ZONE_OK=$(echo "$ZONE_RESP" | jq -r '.success')
[ "$ZONE_OK" != "true" ] && error "Ошибка авторизации/токена: $(echo "$ZONE_RESP" | jq -r '.errors')"

ZONE_ID=$(echo "$ZONE_RESP" | jq -r '.result[0].id')
[ -z "$ZONE_ID" ] || [ "$ZONE_ID" == "null" ] && error "Зона ${ROOT_DOMAIN} не найдена в этом аккаунте Cloudflare"

info "Zone ID: ${ZONE_ID}"

# ---------- ввод доменов Remnawave ----------
echo
read -rp "Домен панели Remnawave (например panel.${ROOT_DOMAIN}): " PANEL_DOMAIN
[ -z "$PANEL_DOMAIN" ] && error "Домен панели обязателен"

read -rp "IP сервера с панелью и Caddy: " SERVER_IP
[ -z "$SERVER_IP" ] && error "IP сервера обязателен"

read -rp "Используешь @remnawave/subscription-page? [y/N]: " USE_SUB
USE_SUB=${USE_SUB,,}

if [[ "$USE_SUB" == "y" ]]; then
  read -rp "Домен страницы подписки (например sub.${ROOT_DOMAIN}): " SUB_DOMAIN
  [ -z "$SUB_DOMAIN" ] && error "Домен подписки обязателен"
fi

# ---------- функция: создать/обновить A-запись с proxied=true ----------
upsert_dns_record() {
  local NAME="$1"
  local IP="$2"

  EXISTING=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?type=A&name=${NAME}" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json")

  RECORD_ID=$(echo "$EXISTING" | jq -r '.result[0].id')

  if [ -n "$RECORD_ID" ] && [ "$RECORD_ID" != "null" ]; then
    info "Обновляю существующую запись ${NAME} -> ${IP}"
    curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${RECORD_ID}" \
      -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
      --data "{\"type\":\"A\",\"name\":\"${NAME}\",\"content\":\"${IP}\",\"ttl\":1,\"proxied\":true}" > /dev/null
  else
    info "Создаю новую запись ${NAME} -> ${IP}"
    curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" \
      -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
      --data "{\"type\":\"A\",\"name\":\"${NAME}\",\"content\":\"${IP}\",\"ttl\":1,\"proxied\":true}" > /dev/null
  fi
}

upsert_dns_record "$PANEL_DOMAIN" "$SERVER_IP"
[[ "$USE_SUB" == "y" ]] && upsert_dns_record "$SUB_DOMAIN" "$SERVER_IP"

# ---------- SSL/TLS режим: Full (strict) ----------
info "Включаю SSL Full (strict)"
curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/settings/ssl" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
  --data '{"value":"strict"}' > /dev/null

info "Включаю Always Use HTTPS"
curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/settings/always_use_https" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
  --data '{"value":"on"}' > /dev/null

info "Включаю Automatic HTTPS Rewrites"
curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/settings/automatic_https_rewrites" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
  --data '{"value":"on"}' > /dev/null

info "Включаю Bot Fight Mode"
curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/settings/bot_fight_mode" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
  --data '{"value":"on"}' > /dev/null || warn "Bot Fight Mode не включился (может требовать другой тариф) — пропускаю"

# ---------- Rate Limiting (L7 DDoS) только для panel/sub ----------
info "Настраиваю Rate Limiting правила для Remnawave..."

RULESET_RESP=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets/phases/http_ratelimit/entrypoint" \
  -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json")

RULESET_ID=$(echo "$RULESET_RESP" | jq -r '.result.id // empty')

add_rate_rule() {
  local DESC="$1"
  local EXPR="$2"
  local LIMIT="$3"
  local PERIOD="$4"
  local TIMEOUT="$5"

  curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets/${RULESET_ID}/rules" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
    --data "{
      \"description\": \"${DESC}\",
      \"expression\": \"${EXPR}\",
      \"action\": \"block\",
      \"ratelimit\": {
        \"characteristics\": [\"ip.src\"],
        \"period\": ${PERIOD},
        \"requests_per_period\": ${LIMIT},
        \"mitigation_timeout\": ${TIMEOUT}
      }
    }" > /dev/null
}

if [ -z "$RULESET_ID" ] || [ "$RULESET_ID" == "null" ]; then
  info "Ruleset rate-limit ещё не существует, создаю с первым правилом (панель)"
  CREATE_RESP=$(curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/rulesets" \
    -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
    --data "{
      \"name\": \"Remnawave L7 protection\",
      \"kind\": \"zone\",
      \"phase\": \"http_ratelimit\",
      \"rules\": [{
        \"description\": \"Panel rate limit\",
        \"expression\": \"(http.host eq \\\"${PANEL_DOMAIN}\\\")\",
        \"action\": \"block\",
        \"ratelimit\": {
          \"characteristics\": [\"ip.src\"],
          \"period\": 60,
          \"requests_per_period\": 60,
          \"mitigation_timeout\": 600
        }
      }]
    }")
  RULESET_ID=$(echo "$CREATE_RESP" | jq -r '.result.id')
  info "Ruleset создан, ID: ${RULESET_ID}"
else
  add_rate_rule "Panel rate limit" "(http.host eq \\\"${PANEL_DOMAIN}\\\")" 60 60 600
fi

if [[ "$USE_SUB" == "y" ]]; then
  add_rate_rule "Subscription rate limit" "(http.host eq \\\"${SUB_DOMAIN}\\\")" 120 60 300
fi

echo
echo "=================================================="
echo " Готово!"
echo " DNS: ${PANEL_DOMAIN} -> ${SERVER_IP} (proxied)"
[[ "$USE_SUB" == "y" ]] && echo " DNS: ${SUB_DOMAIN} -> ${SERVER_IP} (proxied)"
echo " SSL: Full (strict), Always HTTPS, Bot Fight Mode"
echo " Rate Limiting: настроен для panel$( [[ "$USE_SUB" == "y" ]] && echo " и sub" )"
echo "=================================================="
echo
warn "Cloudflare Access (Zero Trust) для ${PANEL_DOMAIN} нужно настроить ВРУЧНУЮ через дашборд:"
warn "one.dash.cloudflare.com -> Access -> Applications -> Add an application -> Self-hosted"