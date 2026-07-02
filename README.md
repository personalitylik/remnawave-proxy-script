# Reverse Proxy + DDoS Protection Toolkit

> ⚠️ **Тестовая версия.** Скрипты писались и проверялись на одном личном тестовом сервере. Возможны баги, нестыковки в отдельных сценариях (другие версии Docker/ОС, нестандартные конфигурации ботов и т.д.). Перед использованием в проде — прочитай, что делает каждый скрипт, и проверь на тестовом окружении. Если что-то не работает — открывай Issue, будет дорабатываться.

Набор скриптов для быстрой установки защищённого реверс-прокси (Caddy) перед **Remnawave** (панель + подписка) и **Bedolaga** (сайт кабинета + вебхуки), плюс автоматическая настройка Cloudflare (DNS, WAF, Rate Limiting) и firewall на уровне сервера (Docker + iptables).

Все скрипты интерактивные — задают вопросы (домен, имена контейнеров, режимы) и сами всё собирают. Ничего руками редактировать не нужно.

---

## ⚠️ Перед началом — важно понять порядок защиты

Это НЕ взаимозаменяемые варианты, а слои друг поверх друга:

1. **Firewall хостера** (Cloud Firewall / Security Groups) — если твой провайдер это предоставляет (Hetzner, DigitalOcean, AWS, Timeweb Cloud и т.д.) — настрой его **в первую очередь**, через панель хостера. Это самый надёжный слой, фильтрация происходит до пакета вообще на уровне сети провайдера.
2. **Firewall на сервере** (`firewall-hardening.sh` из этого репо) — обязателен, если у хостера нет встроенного облачного firewall, либо как дополнительный слой поверх первого. Блокирует прямой доступ по IP в обход Cloudflare на уровне Docker/iptables.
3. **Cloudflare** (DNS proxy + WAF + Rate Limiting) — обязателен в любом случае, это L7-защита, не альтернатива первым двум пунктам.

Используй все три, если возможно. Если у хостера нет своего firewall — шаг 2 обязателен, иначе Cloudflare легко обойти, просто узнав реальный IP сервера.

---

## Требования

- Ubuntu/Debian сервер с установленным Docker
- Уже установленная Remnawave-панель (для remnawave-скриптов) и/или уже запущенный Bedolaga-бот (для bedolaga-скриптов)
- Домен, подключённый к Cloudflare (Nameservers переключены на Cloudflare)
- Root-доступ по SSH

---

## Быстрый старт

Каждый скрипт запускается одной командой — она скачивает файл с GitHub и сразу выполняет его, ничего сохранять на диск вручную не нужно.

**Прежде чем копировать команды ниже** — замени в них `ТВОЙ_НИК` и `ТВОЙ_РЕПО` на свои реальные значения один раз (например `pyiron` и `proxy-scripts`), либо сделай `Find & Replace` по всему README перед публикацией. Дальше эти команды копируются как есть, без правок.

Как узнать правильный адрес своего файла: открой файл в репозитории на github.com → кнопка **Raw** → скопируй URL из адресной строки.

Полный список команд, в порядке выполнения:

```bash
# Шаг 1 — Firewall сервера (на КАЖДОМ сервере)
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/firewall-hardening.sh)

# Шаг 2 — Remnawave Reverse Proxy (сервер с панелью)
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/install-remnawave-caddy.sh)

# Шаг 3 — Bedolaga Reverse Proxy (сервер с ботом)
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/install-bedolaga.sh)

# Шаг 4 — Cloudflare для Remnawave (с любой машины)
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/cloudflare-setup-remnawave.sh)

# Шаг 5 — Cloudflare для Bedolaga-вебхука (с любой машины)
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/cloudflare-setup-bedolaga-webhook.sh)
```

Подробное описание каждого шага — ниже.

---

## Шаг 1. Firewall сервера (делать в первую очередь, на КАЖДОМ сервере)

Отключает уязвимый `docker-proxy`, закрывает прямой доступ к 443/80 в обход Cloudflare, настраивает SSH-защиту, ставит cron на еженедельное обновление IP-диапазонов Cloudflare.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/firewall-hardening.sh)
```

Выполнять **на каждом сервере отдельно** (и там, где Remnawave, и там, где Bedolaga).

Скрипт спросит:
- Ограничить SSH конкретным IP или оставить открытым + fail2ban
- Нужны ли доп. порты наружу (например VPN inbound, если на сервере есть нода)

---

## Шаг 2. Reverse Proxy — Remnawave (панель + подписка)

Устанавливает Caddy с MFA-защитой панели, кастомным/чистым URL на выбор, и открытым `/api/*` для интеграций (ботов на других серверах).

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/install-remnawave-caddy.sh)
```

Требует: уже установленная панель Remnawave, сеть `remnawave-network` должна существовать.

Спросит:
- Домен панели, домен подписки (опционально)
- Режим доступа: чистый URL / скрытый секретный путь
- Открывать ли `/api/*` (нужно, если бот на другом сервере ходит по Bearer-токену)
- MFA включать/отключать
- Логин/пароль для входного экрана Caddy (это НЕ логин от самой панели Remnawave)

---

## Шаг 3. Reverse Proxy — Bedolaga (сайт кабинета + вебхук)

Устанавливает Caddy для сайта кабинета и/или вебхука (Telegram/Remnawave/платёжки), в одном или обоих режимах на выбор.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/install-bedolaga.sh)
```

Требует: уже запущенный контейнер бота, известную docker-сеть бота (скрипт сам покажет список).

Спросит:
- Имя сети бота, имя контейнера, порт
- Ставить ли сайт (домен + режим фронта: готовый контейнер / статика с диска)
- Ставить ли вебхук (домен + режим: проксировать всё / только известные пути вебхуков)

---

## Шаг 4. Cloudflare — Remnawave (DNS + WAF + Rate Limit)

Настраивает DNS-записи (Proxied), SSL Full (strict), Bot Fight Mode, Rate Limiting для `panel`/`sub`.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/cloudflare-setup-remnawave.sh)
```

Нужен **Cloudflare API Token** (Custom token: `Zone:DNS:Edit`, `Zone:Zone Settings:Edit`, `Zone:WAF:Edit`, на конкретную зону) — создаётся в `dash.cloudflare.com → My Profile → API Tokens → Create Token`.

Можно запускать с любой машины, необязательно с самого сервера.

---

## Шаг 5. Cloudflare — Bedolaga вебхук (без Captcha/Challenge)

Отдельная, более деликатная настройка именно для домена вебхука — без JS Challenge/Captcha (иначе Telegram и платёжки будут получать 403), плюс автоматическое исправление дублей DNS-записи, если бот раньше висел на двух IP одновременно.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/personalitylik/remnawave-proxy-script/main/cloudflare-setup-bedolaga-webhook.sh)
```

Тот же Cloudflare API Token, что и в шаге 4.

---

## После установки — обязательно вручную в Cloudflare

Эти пункты API не всегда покрывает надёжно, сделай руками (2-3 минуты):

1. **SSL/TLS → Edge Certificates → Minimum TLS Version** → выставить **TLS 1.2** (НЕ 1.3 — отсечёт часть легитимных клиентов/интеграций)
2. **SSL/TLS → Edge Certificates → HSTS** → включить, Max Age 6 months, **No-Sniff Header** включить. **Preload — НЕ включать** (риск заблокировать сайт надолго, откатить сложно).
3. **DNS → добавить CAA-записи**, чтобы ограничить, кто может выпускать сертификаты на домен:
0 issue "letsencrypt.org"
0 issue "pki.goog"
4. **Access (Zero Trust) → Applications** — по желанию, доп. экран входа перед панелью Remnawave (Self-hosted application на `panel.домен`, Policy — например Email OTP).

---

## Проверка результата

Прямой доступ к серверу по IP должен быть заблокирован, домен через Cloudflare — работать нормально.

```bash
# Проверка через домен — должен нормально отвечать
curl -I https://твой_домен/

# Проверка прямого доступа по IP — должно быть "Connection timed out"
# НЕ используй `nc` из Git Bash на Windows — известный баг, показывает "open" даже когда закрыто.
curl -v --connect-timeout 5 telnet://IP_СЕРВЕРА:443
```

Оценка TLS-конфигурации:
```bash
docker run --rm -ti drwetter/testssl.sh https://твой_домен
```
После выполнения пунктов "После установки" выше — `Overall Grade` должен быть **A**.

---

## Структура репозитория
firewall-hardening.sh                  — firewall сервера (Docker + iptables + Cloudflare IP)
install-remnawave-caddy.sh             — reverse proxy для Remnawave (panel + sub)
install-bedolaga.sh                    — reverse proxy для Bedolaga (сайт + вебхук)
cloudflare-setup-remnawave.sh          — Cloudflare DNS/WAF для Remnawave
cloudflare-setup-bedolaga-webhook.sh   — Cloudflare DNS/WAF для Bedolaga (без challenge)
README.md

---

## Известные грабли (сэкономят тебе часы)

- **Docker + ufw = ufw не фильтрует докер-порты.** Docker пишет свои правила напрямую в iptables, минуя ufw. Решение — `firewall-hardening.sh` работает через цепочку `DOCKER-USER` напрямую, а не через ufw.
- **userland-proxy у Docker должен быть выключен** (`/etc/docker/daemon.json` → `"userland-proxy": false`), иначе `docker-proxy` процесс слушает порт в обход iptables-фильтрации вообще. Скрипт делает это автоматически.
- **Не ставь Cloudflare Under Attack Mode / JS Challenge на домен вебхука** — Telegram, YooKassa, CryptoBot начнут получать 403 и просто перестанут доставлять апдейты.
- **В репозитории `remnawave/caddy-with-auth` названия некоторых Caddyfile-пресетов не совпадают с реальным содержимым** (проверено вручную) — `install-remnawave-caddy.sh` уже учитывает это и берёт правильные файлы.
- Тестируй блокировку портов через `curl`, не через `nc` в Git Bash на Windows — у него баг, показывает "open" даже при реальном таймауте.

---

## Дисклеймер

Это тестовая версия набора скриптов, написанная и проверенная на одном личном сервере — возможны краевые случаи, которые не покрыты (другие дистрибутивы, версии Docker, нестандартные конфигурации ботов/панели). Перед использованием в проде — прочитай, что делает каждый скрипт, особенно `firewall-hardening.sh` (может временно повлиять на SSH-доступ, если неправильно ответить на вопросы). Автор не несёт ответственности за отрезанный от сервера SSH или другие последствия — читай подсказки скрипта внимательно и тестируй сначала на некритичном сервере.

---

## Поддержать проект

Если скрипты сэкономили тебе время — можно закинуть на разработку и поддержку:

- **TON:** `UQA2ME-QLUHGeWCJFyfNcx5uvvaUZ081FDNqDcEiCGdiixAP`
