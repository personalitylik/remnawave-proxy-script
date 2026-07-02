#!/usr/bin/env bash
set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()  { echo -e "${GREEN}[+]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[x]${NC} $1"; exit 1; }

echo "=================================================="
echo " Firewall Hardening — Docker + Cloudflare-only 443/80"
echo "=================================================="
echo
echo "Подходит для любого сервера с Docker + Caddy за Cloudflare:"
echo "  - Remnawave (panel + sub)"
echo "  - Bedolaga (сайт + webhook)"
echo "  - любой другой прокси на 443/80"
echo

[ "$EUID" -ne 0 ] && error "Запусти от root (sudo ./firewall-hardening.sh)"

command -v docker >/dev/null 2>&1 || error "Docker не установлен"

# ---------- Шаг 1: узнаём SSH-порт, чтобы не отрезать себя ----------
SSH_PORT=$(grep -iE "^Port " /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | head -1)
SSH_PORT=${SSH_PORT:-22}
info "Обнаружен SSH-порт: ${SSH_PORT}"

read -rp "Ограничить SSH только твоим текущим IP? [y/N]: " RESTRICT_SSH
RESTRICT_SSH=${RESTRICT_SSH,,}

if [[ "$RESTRICT_SSH" == "y" ]]; then
  MY_IP=$(curl -s -4 ifconfig.me || true)
  if [ -z "$MY_IP" ]; then
    warn "Не удалось определить твой IP автоматически."
    read -rp "Введи свой IP вручную: " MY_IP
  else
    read -rp "Твой текущий внешний IP определён как ${MY_IP} — верно? [Y/n]: " CONFIRM_IP
    CONFIRM_IP=${CONFIRM_IP:-y}
    if [[ "${CONFIRM_IP,,}" != "y" ]]; then
      read -rp "Введи правильный IP: " MY_IP
    fi
  fi
  [ -z "$MY_IP" ] && error "IP не задан, прерываю — не хочу отрезать тебя от SSH"
fi

# ---------- Шаг 2: узнаём, какие порты реально нужны наружу ----------
echo
echo "Стандартно наружу нужны только 443 и 80 (HTTPS/HTTP через Cloudflare)."
read -rp "Есть ли ещё порты, которые должны быть открыты ВСЕМ (например VPN inbound на этом сервере)? Через пробел, Enter если нет: " EXTRA_PORTS

# ---------- Шаг 3: отключаем userland-proxy у Docker ----------
echo
info "Проверяю /etc/docker/daemon.json..."

DAEMON_JSON="/etc/docker/daemon.json"

if [ -f "$DAEMON_JSON" ]; then
  if grep -q '"userland-proxy"' "$DAEMON_JSON"; then
    info "userland-proxy уже присутствует в конфиге, проверяю значение..."
    if grep -q '"userland-proxy":[[:space:]]*false' "$DAEMON_JSON"; then
      info "Уже отключено, пропускаю"
    else
      warn "userland-proxy установлен в true — меняю на false"
      sed -i 's/"userland-proxy":[[:space:]]*true/"userland-proxy": false/' "$DAEMON_JSON"
      DOCKER_RESTART_NEEDED=1
    fi
  else
    warn "Файл существует, но без userland-proxy — добавляю ключ"
    cp "$DAEMON_JSON" "${DAEMON_JSON}.bak.$(date +%s)"
    # добавляем ключ в существующий JSON через python (безопаснее ручного sed)
    python3 - << PYEOF
import json
path = "$DAEMON_JSON"
with open(path) as f:
    data = json.load(f)
data["userland-proxy"] = False
with open(path, "w") as f:
    json.dump(data, f, indent=2)
PYEOF
    DOCKER_RESTART_NEEDED=1
  fi
else
  info "Файла нет, создаю новый"
  cat > "$DAEMON_JSON" << 'EOF'
{
  "userland-proxy": false
}
EOF
  DOCKER_RESTART_NEEDED=1
fi

if [ "${DOCKER_RESTART_NEEDED:-0}" == "1" ]; then
  info "Перезапускаю Docker (контейнеры перезапустятся)..."
  systemctl restart docker
  sleep 5
fi

if ps aux | grep -v grep | grep -q docker-proxy; then
  warn "docker-proxy всё ещё запущен — попробуй вручную: systemctl restart docker && cd <папка с compose> && docker compose down && docker compose up -d"
else
  info "docker-proxy отключен, порты идут напрямую через iptables DNAT"
fi

# ---------- Шаг 4: устанавливаем iptables-persistent ----------
if ! command -v netfilter-persistent >/dev/null 2>&1; then
  info "Устанавливаю iptables-persistent..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y iptables-persistent >/dev/null 2>&1
fi

# ---------- Шаг 5: пересобираем правила DOCKER-USER ----------
info "Скачиваю актуальные IP-диапазоны Cloudflare..."
CF_IPV4=$(curl -s https://www.cloudflare.com/ips-v4)
CF_IPV6=$(curl -s https://www.cloudflare.com/ips-v6)

[ -z "$CF_IPV4" ] && error "Не удалось скачать список IPv4 Cloudflare, проверь интернет"

info "Очищаю старые правила DOCKER-USER..."
iptables -F DOCKER-USER 2>/dev/null || iptables -N DOCKER-USER

info "Разрешаю established/related соединения..."
iptables -A DOCKER-USER -m state --state RELATED,ESTABLISHED -j ACCEPT

info "Добавляю ACCEPT для диапазонов Cloudflare (443/80)..."
for ip in $CF_IPV4; do
  iptables -A DOCKER-USER -s "$ip" -p tcp --dport 443 -j ACCEPT
  iptables -A DOCKER-USER -s "$ip" -p tcp --dport 80 -j ACCEPT
done

if command -v ip6tables >/dev/null 2>&1 && [ -n "$CF_IPV6" ]; then
  ip6tables -F DOCKER-USER 2>/dev/null || ip6tables -N DOCKER-USER
  ip6tables -A DOCKER-USER -m state --state RELATED,ESTABLISHED -j ACCEPT
  for ip in $CF_IPV6; do
    ip6tables -A DOCKER-USER -s "$ip" -p tcp --dport 443 -j ACCEPT
    ip6tables -A DOCKER-USER -s "$ip" -p tcp --dport 80 -j ACCEPT
  done
fi

# ---------- Шаг 6: дополнительные порты (VPN inbound и т.д.) ----------
if [ -n "$EXTRA_PORTS" ]; then
  for port in $EXTRA_PORTS; do
    info "Открываю порт ${port} для всех (VPN/дополнительный сервис)"
    iptables -A DOCKER-USER -p tcp --dport "$port" -j ACCEPT
    iptables -A DOCKER-USER -p udp --dport "$port" -j ACCEPT
  done
fi

# ---------- Шаг 7: финальный DROP на 443/80 для всех остальных ----------
info "Добавляю DROP для всех остальных источников на 443/80..."
iptables -A DOCKER-USER -p tcp --dport 443 -j DROP
iptables -A DOCKER-USER -p tcp --dport 80 -j DROP

info "Сохраняю правила..."
netfilter-persistent save >/dev/null 2>&1

# ---------- Шаг 8: ufw для SSH (не трогает Docker-порты, они уже под iptables) ----------
if command -v ufw >/dev/null 2>&1; then
  info "Настраиваю ufw для SSH..."
  if [[ "$RESTRICT_SSH" == "y" ]]; then
    ufw delete allow "${SSH_PORT}/tcp" 2>/dev/null || true
    ufw allow from "$MY_IP" to any port "$SSH_PORT" proto tcp
    info "SSH ограничен только IP ${MY_IP}"
  else
    ufw allow "${SSH_PORT}/tcp" 2>/dev/null || true
    warn "SSH открыт всем — рекомендую fail2ban как минимум"
  fi

  if ! ufw status | grep -q "Status: active"; then
    ufw default deny incoming
    ufw default allow outgoing
    echo "y" | ufw enable
  fi
fi

# ---------- Шаг 9: fail2ban для SSH, если не ограничили по IP ----------
if [[ "$RESTRICT_SSH" != "y" ]]; then
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    info "Ставлю fail2ban (раз SSH открыт всем)..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y fail2ban >/dev/null 2>&1
    systemctl enable --now fail2ban >/dev/null 2>&1
  fi
fi

# ---------- Шаг 10: cron на еженедельное обновление IP Cloudflare ----------
CRON_SCRIPT="/opt/docker-firewall-update.sh"
cat > "$CRON_SCRIPT" << 'CRONEOF'
#!/bin/bash
set -e
CF_IPV4=$(curl -s https://www.cloudflare.com/ips-v4)
CF_IPV6=$(curl -s https://www.cloudflare.com/ips-v6)

iptables -F DOCKER-USER 2>/dev/null || iptables -N DOCKER-USER
iptables -A DOCKER-USER -m state --state RELATED,ESTABLISHED -j ACCEPT
for ip in $CF_IPV4; do
  iptables -A DOCKER-USER -s "$ip" -p tcp --dport 443 -j ACCEPT
  iptables -A DOCKER-USER -s "$ip" -p tcp --dport 80 -j ACCEPT
done

if command -v ip6tables >/dev/null 2>&1 && [ -n "$CF_IPV6" ]; then
  ip6tables -F DOCKER-USER 2>/dev/null || ip6tables -N DOCKER-USER
  ip6tables -A DOCKER-USER -m state --state RELATED,ESTABLISHED -j ACCEPT
  for ip in $CF_IPV6; do
    ip6tables -A DOCKER-USER -s "$ip" -p tcp --dport 443 -j ACCEPT
    ip6tables -A DOCKER-USER -s "$ip" -p tcp --dport 80 -j ACCEPT
  done
fi

iptables -A DOCKER-USER -p tcp --dport 443 -j DROP
iptables -A DOCKER-USER -p tcp --dport 80 -j DROP

netfilter-persistent save
echo "$(date): Cloudflare IP список обновлён" >> /var/log/docker-firewall-update.log
CRONEOF

chmod +x "$CRON_SCRIPT"

if ! crontab -l 2>/dev/null | grep -q "docker-firewall-update.sh"; then
  (crontab -l 2>/dev/null; echo "0 4 * * 0 ${CRON_SCRIPT} >> /var/log/docker-firewall-update.log 2>&1") | crontab -
  info "Добавлен cron: обновление IP Cloudflare каждое воскресенье в 4:00"
fi

echo
echo "=================================================="
echo " Готово!"
echo "=================================================="
echo " - userland-proxy: отключен"
echo " - DOCKER-USER: только Cloudflare на 443/80, остальное DROP"
[ -n "$EXTRA_PORTS" ] && echo " - Дополнительно открыты порты: ${EXTRA_PORTS}"
if [[ "$RESTRICT_SSH" == "y" ]]; then
  echo " - SSH (${SSH_PORT}): ограничен IP ${MY_IP}"
else
  echo " - SSH (${SSH_PORT}): открыт всем + fail2ban"
fi
echo " - Cron: автообновление IP Cloudflare еженедельно"
echo "=================================================="
echo
warn "ВАЖНО: проверь работу твоих доменов ПРЯМО СЕЙЧАС:"
echo "  curl -I https://твой_домен/"
echo
warn "И проверь блокировку прямого доступа (НЕ через nc в Git Bash — он врёт, используй curl):"
echo "  curl -v --connect-timeout 5 telnet://ТВОЙ_IP:443"
echo "  (ожидается: Connection timed out)"