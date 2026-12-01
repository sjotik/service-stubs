#!/usr/bin/env bash
# =====================================================================
#  Установка Nextcloud-заглушки на сервер с nginx (Debian/Ubuntu layout).
#  Запускать от root на целевом сервере из каталога nc-stub.
#
#  Настройка через переменные окружения:
#    DOMAIN      — имя сайта (server_name), напр. cloud.example.com   [обязательно]
#    SSL_CERT    — путь к fullchain сертификату   (не нужен при HTTP_ONLY=1)
#    SSL_KEY     — путь к приватному ключу         (не нужен при HTTP_ONLY=1)
#    INSTALL_DIR — куда положить статику   (по умолчанию /var/www/nc-stub/www)
#    HTTP_ONLY   — 1: обслуживать по обычному HTTP без TLS (для локальных проверок)
#    HTTP_PORT   — порт для HTTP_ONLY (по умолчанию 80)
#    MAJOR_POLICY— same | latest для автообновления (по умолчанию same)
#    CRON_SCHEDULE — расписание cron (по умолчанию "17 4 * * 1" — раз в неделю)
#    DISABLE_DEFAULT_SITE — 1: отключить дефолтный сайт nginx (по умолчанию 0)
#    FORCE       — 1: игнорировать обнаруженный конфликт по домену/порту (на свой риск)
#    ACCEPT_INSTALL_UTIL — yes: ставить недостающие пакеты через apt без вопроса
#                  (без ключа — вопрос [y/N] в интерактиве, иначе стоп)
#    WITH_AUTOUPDATE — yes: автообновление версии (cron + python3); no — без него
#    WITH_COTURN — yes: поставить coturn (3478); no — без него
#    WITH_ALL    — yes: всё дополнительное без вопросов (подробнее: --help)
#
#  Прод (TLS):
#    sudo DOMAIN=cloud.example.com \
#         SSL_CERT=/etc/letsencrypt/live/cloud.example.com/fullchain.pem \
#         SSL_KEY=/etc/letsencrypt/live/cloud.example.com/privkey.pem \
#         bash scripts/install.sh
#  Локально по HTTP:
#    sudo DOMAIN=localhost HTTP_ONLY=1 HTTP_PORT=8080 bash scripts/install.sh
# =====================================================================
set -euo pipefail

usage() { cat <<'USAGE'
Установка Nextcloud-заглушки на nginx. Параметры передаются переменными окружения.

ОБЯЗАТЕЛЬНЫЕ:
  DOMAIN       имя сайта (server_name), напр. example.com
  SSL_CERT     путь к fullchain-сертификату   (обязателен, кроме HTTP_ONLY=1)
  SSL_KEY      путь к приватному ключу         (обязателен, кроме HTTP_ONLY=1)

НЕОБЯЗАТЕЛЬНЫЕ:
  LISTEN_ADDR  адрес прослушивания, напр. 127.0.0.1 (loopback под фронт-прокси).
               Пусто = все интерфейсы (v4+v6).
  PORT         порт прослушивания. По умолчанию 443 (TLS) или 80 (HTTP_ONLY).
  HTTP_ONLY=1  plain HTTP без TLS (SSL_CERT/SSL_KEY не нужны).
  HTTP_PORT    старый алиас PORT для HTTP_ONLY (по умолчанию 80).
  INSTALL_DIR  куда положить статику (по умолчанию /var/www/nc-stub/www).
  ACCEPT_INSTALL_UTIL=yes  ставить недостающие пакеты (nginx, утилиты) через apt без вопроса.
               Без ключа — спросит [y/N] при интерактивном запуске, иначе стоп.
  FORCE=1               игнорировать конфликт по домену/порту.
  WITH_ALL=yes          всё дополнительное без вопросов: ACCEPT_INSTALL_UTIL, WITH_AUTOUPDATE,
                        WITH_COTURN (явный ключ важнее: WITH_ALL=yes WITH_COTURN=no). FORCE не включает.
  DISABLE_DEFAULT_SITE=1  отключить дефолтный сайт nginx.
  RELOAD_CMD   команда перезагрузки (по умолчанию: systemctl reload nginx).
  WITH_AUTOUPDATE=yes  включить автообновление версии (cron + python3) без вопроса; =no — не включать.
  WITH_COTURN=yes  поставить coturn-прикрытие (decoy TURN на 3478/udp+tcp) без вопроса; =no — нет.
               Без этих ключей — спросит при интерактивном запуске, иначе не ставит.
  COTURN_LISTEN_IP  IP для листенера coturn (по умолчанию — IP основного интерфейса).

ПРИМЕРЫ:
  # standalone TLS на :443 (+ редирект с :80)
  sudo DOMAIN=cloud.example.com SSL_CERT=/…/fullchain.pem SSL_KEY=/…/privkey.pem bash scripts/install.sh
  # за xray (SNI-passthrough): свой серт на loopback-порту
  sudo DOMAIN=cloud.example.com SSL_CERT=/…/fullchain.pem SSL_KEY=/…/privkey.pem \
       LISTEN_ADDR=127.0.0.1 PORT=8443 bash scripts/install.sh
  # локальный тест без TLS
  sudo DOMAIN=localhost HTTP_ONLY=1 PORT=8080 bash scripts/install.sh
USAGE
}
case "${1:-}" in -h|--help|help) usage; exit 0;; esac

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # каталог nc-stub

DOMAIN="${DOMAIN:-}"
SSL_CERT="${SSL_CERT:-}"
SSL_KEY="${SSL_KEY:-}"
INSTALL_DIR="${INSTALL_DIR:-/var/www/nc-stub/www}"
NGINX_ETC="${NGINX_ETC:-/etc/nginx}"
HTTP_ONLY="${HTTP_ONLY:-0}"
HTTP_PORT="${HTTP_PORT:-80}"
LISTEN_ADDR="${LISTEN_ADDR:-}"   # адрес прослушивания в HTTP_ONLY: напр. 127.0.0.1 (loopback); пусто=все интерфейсы
MAJOR_POLICY="${MAJOR_POLICY:-same}"
CRON_SCHEDULE="${CRON_SCHEDULE:-17 4 * * 1}"   # раз в неделю (пн 04:17); напр. месяц: "17 4 1 * *"
DISABLE_DEFAULT_SITE="${DISABLE_DEFAULT_SITE:-0}"  # 1 — отключить дефолтный сайт nginx
RELOAD_CMD="${RELOAD_CMD:-systemctl reload nginx}"
ACCEPT_INSTALL_UTIL="${ACCEPT_INSTALL_UTIL:-}"
WITH_AUTOUPDATE="${WITH_AUTOUPDATE:-}"
WITH_COTURN="${WITH_COTURN:-}"
WITH_ALL="${WITH_ALL:-}"
# «да» в любом регистре: 1, y, yes, да
is_yes() { case "$1" in 1|[yY]|[yY][eE][sS]|да|Да|ДА) return 0 ;; *) return 1 ;; esac; }
if is_yes "$WITH_ALL"; then   # всё дополнительное без вопросов; явно заданный ключ важнее
    : "${ACCEPT_INSTALL_UTIL:=yes}"; : "${WITH_AUTOUPDATE:=yes}"; : "${WITH_COTURN:=yes}"
fi
FORCE="${FORCE:-0}"
CONF_NAME="nextcloud-stub.conf"

die(){ echo "ОШИБКА: $*" >&2; exit 1; }
info(){ echo ">>> $*"; }
esc(){ printf '%s' "$1" | sed 's/[&/\]/\\&/g'; }   # экранирование для sed-замены

# вопрос да/нет: $1 — значение ключа (yes/no, пусто — спросить), $2 — текст вопроса.
# Без ключа и без терминала — «нет».
ask_yes() {
    local a="$1"
    if [ -z "$a" ]; then
        if [ -t 0 ]; then
            printf '%s [y/N]: ' "$2"
            IFS= read -r a || a=""
        fi
    fi
    is_yes "$a"
}

# ---------- preflight: окружение ----------
[ "$(id -u)" = "0" ] || die "запустите от root (sudo)"
[ -n "$DOMAIN" ] || die "не задан DOMAIN (напр. DOMAIN=cloud.example.com)"

# каталог с исходниками заглушки цел?
[ -d "$SRC/www" ] && [ -f "$SRC/nginx/nextcloud-stub.conf" ] \
    || die "каталог nc-stub повреждён: нет www/ или nginx/nextcloud-stub.conf"

# TLS: сертификат и ключ
if [ "$HTTP_ONLY" != "1" ]; then
    [ -n "$SSL_CERT" ] || die "не задан SSL_CERT (путь к fullchain), либо HTTP_ONLY=1 для локального теста"
    [ -n "$SSL_KEY" ]  || die "не задан SSL_KEY (путь к приватному ключу)"
    if [ ! -f "$SSL_CERT" ] || [ ! -f "$SSL_KEY" ]; then
        echo "Сертификат/ключ не найдены:"
        echo "    SSL_CERT=$SSL_CERT"
        echo "    SSL_KEY=$SSL_KEY"
        if command -v certbot >/dev/null 2>&1; then
            die "получите сертификат, напр.: certbot certonly --nginx -d $DOMAIN"
        else
            die "нет и certbot. Установите (apt install certbot python3-certbot-nginx) и выпустите сертификат, либо укажите существующие пути"
        fi
    fi
fi

# ---------- зависимости: проверка / установка ----------
# Отсутствующие команды предлагается поставить через apt (пакеты Debian/Ubuntu):
# ACCEPT_INSTALL_UTIL=yes — без вопроса; иначе вопрос [y/N] (интерактивно) либо стоп.
# apt без чтения терминала; если apt/dpkg заняты (напр. unattended-upgrades) — ждём до 10 минут
apt_get() {
    local err t=0 rc
    err="$(mktemp)"
    while :; do
        rc=0
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 "$@" </dev/null 2>"$err" || rc=$?
        if [ "$rc" != 0 ] && grep -q 'Could not get lock' "$err" && [ "$t" -lt 600 ]; then
            [ "$t" = 0 ] && info "apt/dpkg занят другим процессом — жду (до 10 мин)"
            sleep 5; t=$((t + 5)); continue
        fi
        cat "$err" >&2; rm -f "$err"
        return "$rc"
    done
}
ensure_deps() {
    local missing="" pkgs="" c p
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 && continue
        missing="$missing $c"
        case "$c" in
            find|xargs)       p=findutils ;;
            cp|ln|head|tr|od) p=coreutils ;;
            *)                p="$c" ;;
        esac
        case " $pkgs " in *" $p "*) ;; *) pkgs="$pkgs $p" ;; esac
    done
    [ -z "$missing" ] && return 0
    echo "Не хватает:$missing (пакеты:$pkgs)"
    command -v apt-get >/dev/null 2>&1 || die "apt-get не найден — установите вручную:$pkgs"
    ask_yes "$ACCEPT_INSTALL_UTIL" "Установить через apt:$pkgs?" \
        || die "установите:$pkgs (или запустите с ACCEPT_INSTALL_UTIL=yes)"
    info "ставлю (apt):$pkgs"
    apt_get update -y
    # shellcheck disable=SC2086
    apt_get install -y $pkgs
    for c in $missing; do
        command -v "$c" >/dev/null 2>&1 || die "$c так и не доступен после установки"
    done
}
AUTOUPDATE=0
ask_yes "$WITH_AUTOUPDATE" "Включить автообновление версии (нужны cron и python3)?" && AUTOUPDATE=1
NEED="nginx sed find xargs cp ln head tr"
[ "$AUTOUPDATE" = "1" ] && NEED="$NEED python3 cron"
# shellcheck disable=SC2086
ensure_deps $NEED

# nginx рабочий?
nginx -t >/dev/null 2>&1 || echo "ВНИМАНИЕ: текущий 'nginx -t' уже возвращает ошибку — проверьте существующий конфиг"

# случайное имя сессионной cookie в стиле Nextcloud (oc + 11 символов)
SESSNAME="oc$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'a-z0-9' | head -c 11)"

# ---------- режим / порт прослушивания ----------
# режим/порт/ssl: TLS -> :443 ssl (дефолт); HTTP_ONLY -> :80 без ssl.
# PORT задаёт порт прослушивания; HTTP_PORT — старый алиас (только HTTP_ONLY).
# LISTEN_ADDR (напр. 127.0.0.1) -> слушать только этот адрес (loopback под фронт-прокси/xray),
# пусто -> все интерфейсы (v4+v6).
LOC_SNIPPET="ncstub_locations.conf"
MAPS_SNIPPET="ncstub_maps.conf"
if [ "$HTTP_ONLY" = "1" ]; then
    LISTEN_PORT="${PORT:-${HTTP_PORT:-80}}"; SSL_SFX=""
else
    LISTEN_PORT="${PORT:-443}"; SSL_SFX=" ssl"
fi
if [ -n "$LISTEN_ADDR" ]; then
    LISTEN_DIRECTIVES="    listen ${LISTEN_ADDR}:${LISTEN_PORT}${SSL_SFX};"
else
    LISTEN_DIRECTIVES="    listen ${LISTEN_PORT}${SSL_SFX};
    listen [::]:${LISTEN_PORT}${SSL_SFX};"
fi

# ---------- проверка конфликта по домену/порту (до записи конфига) ----------
# Конфликт = чужой server-блок с тем же server_name на том же порту (свой файл пропускаем).
CHECK_PORTS="$LISTEN_PORT"
if [ "$HTTP_ONLY" != "1" ] && [ -z "$LISTEN_ADDR" ] && [ "$LISTEN_PORT" = "443" ]; then
    CHECK_PORTS="$CHECK_PORTS 80"   # + редирект HTTP->HTTPS
fi
CONFLICTS="$(nginx -T 2>/dev/null | awk -v d="$DOMAIN" -v self="$CONF_NAME" -v ports=" $CHECK_PORTS " '
    function server_done(   n, a, i) {
        if (hasname && fbase != self) {
            if (lp == "") lp = " 80"
            n = split(lp, a, " ")
            for (i = 1; i <= n; i++) if (index(ports, " " a[i] " ")) { print f " (порт " a[i] ")"; break }
        }
        insrv = 0
    }
    function stmt_done(   v, i) {
        if (insrv && depth == sdepth + 1) {
            if (cur[1] == "server_name") {
                for (i = 2; i <= nc; i++) if (tolower(cur[i]) == tolower(d)) hasname = 1
            } else if (cur[1] == "listen") {
                v = cur[2]
                if (v ~ /:[0-9]+$/) sub(/.*:/, "", v); else if (v !~ /^[0-9]+$/) v = 80
                lp = lp " " v
            }
        }
        nc = 0
    }
    /^# configuration file / { f = $4; sub(/:$/, "", f); m = split(f, b, "/"); fbase = b[m]; depth = 0; insrv = 0; nc = 0; next }
    {
        line = $0
        gsub(/"[^"]*"/, "S", line); gsub(/\047[^\047]*\047/, "S", line)   # строки в кавычках
        sub(/#.*/, "", line)                                                # комментарии
        gsub(/[{};]/, " & ", line)
        n = split(line, w, /[[:space:]]+/)
        for (j = 1; j <= n; j++) {
            x = w[j]
            if (x == "") continue
            if (x == "{") {
                if (!insrv && nc >= 1 && cur[1] == "server") { insrv = 1; sdepth = depth; hasname = 0; lp = "" }
                depth++; nc = 0
            } else if (x == "}") {
                depth--; nc = 0
                if (insrv && depth == sdepth) server_done()
            } else if (x == ";") {
                stmt_done()
            } else {
                cur[++nc] = x
            }
        }
    }' | sort -u || true)"
if [ -n "$CONFLICTS" ]; then
    echo "ВНИМАНИЕ: домен '$DOMAIN' на этом порту уже обслуживается в:"
    echo "$CONFLICTS" | sed 's/^/    /'
    [ "$FORCE" = "1" ] || die "конфликт конфигурации. Смените DOMAIN/порт, уберите чужой server-блок, или запустите с FORCE=1 (на свой риск). Чужие конфиги не трогаю."
    echo "    FORCE=1 — продолжаю, несмотря на конфликт."
fi

# ---------- 1. статика ----------
info "копирую статику в $INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
cp -a "$SRC/www/." "$INSTALL_DIR/"

info "подставляю домен ($DOMAIN) в текстовые файлы (NCSTUB_HOST)"
find "$INSTALL_DIR" -type f \( -name '*.html' -o -name '*.json' -o -name '*.css' \
     -o -name '*.js' -o -name '*.svg' -o -name '*.txt' -o -name '*.xml' \) -print0 \
  | xargs -0 sed -i "s/NCSTUB_HOST/$(esc "$DOMAIN")/g"

# ---------- 2. сниппеты (заголовки, maps, CSP, локации) ----------
info "устанавливаю сниппеты в $NGINX_ETC/snippets"
mkdir -p "$NGINX_ETC/snippets"
cp "$SRC"/nginx/snippets/*.conf "$NGINX_ETC/snippets/"
sed -i "s/NCSTUB_SESSNAME/$(esc "$SESSNAME")/g" "$NGINX_ETC/snippets/ncstub_hdr_php.conf"
sed -i "s/NCSTUB_ROOT/$(esc "$INSTALL_DIR")/g"   "$NGINX_ETC/snippets/ncstub_locations.conf"

# ---------- 3. конфиг сайта ----------
CONF_OUT="$NGINX_ETC/sites-available/nextcloud-stub.conf"
if [ ! -d "$NGINX_ETC/sites-available" ]; then
    CONF_OUT="$NGINX_ETC/conf.d/nextcloud-stub.conf"   # не-Debian layout
    mkdir -p "$NGINX_ETC/conf.d"
fi
info "пишу конфиг сайта: $CONF_OUT (listen ${LISTEN_ADDR:+$LISTEN_ADDR:}${LISTEN_PORT}${SSL_SFX})"
: > "$CONF_OUT"
[ -n "$MAPS_SNIPPET" ] && echo "include snippets/$MAPS_SNIPPET;" >> "$CONF_OUT"
# HTTP->HTTPS редирект на :80 — только для standalone TLS (дефолт 443, все интерфейсы).
if [ "$HTTP_ONLY" != "1" ] && [ -z "$LISTEN_ADDR" ] && [ "$LISTEN_PORT" = "443" ]; then
    cat >> "$CONF_OUT" <<'REDIR'
server {
    listen 80;
    listen [::]:80;
    server_name __REDIR_DOMAIN__;
    server_tokens off;
    return 301 https://$host$request_uri;
}
REDIR
fi
{
    echo "server {"
    printf '%s
' "$LISTEN_DIRECTIVES"
    echo "    server_name $DOMAIN;"
    if [ "$HTTP_ONLY" != "1" ]; then
        echo "    ssl_certificate     $SSL_CERT;"
        echo "    ssl_certificate_key $SSL_KEY;"
        echo "    ssl_protocols TLSv1.2 TLSv1.3;"
    fi
    echo "    include snippets/$LOC_SNIPPET;"
    echo "}"
} >> "$CONF_OUT"
sed -i "s/__REDIR_DOMAIN__/$(esc "$DOMAIN")/" "$CONF_OUT"

# симлинк в sites-enabled (Debian)
if [ -d "$NGINX_ETC/sites-enabled" ]; then
    ln -sf "$CONF_OUT" "$NGINX_ETC/sites-enabled/nextcloud-stub.conf"
fi

# опционально: отключить дефолтный сайт nginx (по умолчанию не трогаем).
# На доменной TLS-раскатке он не мешает: наш server_name перекрывает default_server.
# Отключать имеет смысл, если хочешь, чтобы заглушка отвечала и на «голый» IP/чужой Host.
if [ "$DISABLE_DEFAULT_SITE" = "1" ]; then
    for d in "$NGINX_ETC/sites-enabled/default" "$NGINX_ETC/conf.d/default.conf"; do
        [ -e "$d" ] && { rm -f "$d"; info "отключён дефолтный сайт: $d"; }
    done
fi

# ---------- 4. права ----------
if id www-data >/dev/null 2>&1; then
    chown -R www-data:www-data "$INSTALL_DIR" || true
fi

# ---------- 5. проверка и перезагрузка ----------
info "проверяю конфиг (nginx -t)"
nginx -t
info "перезагружаю nginx"
$RELOAD_CMD

# ---------- 6. cron автообновления версии ----------
if [ "$AUTOUPDATE" = "1" ]; then
    PY=$(command -v python3)
    # скрипт обновления — в постоянный каталог рядом со статикой (каталог запуска может быть временным)
    UPD_BASE="$(dirname "$INSTALL_DIR")"
    mkdir -p "$UPD_BASE/scripts"
    cp "$SRC/scripts/update_version.py" "$UPD_BASE/scripts/"
    cp "$SRC/VERSION" "$UPD_BASE/VERSION"
    CRON_FILE="/etc/cron.d/nc-stub-version"
    info "ставлю cron автообновления версии ($CRON_SCHEDULE): $CRON_FILE"
    cat > "$CRON_FILE" <<CRON
# Автообновление версии Nextcloud-заглушки, со случайной задержкой запуска.
# Расписание можно поменять здесь (по умолчанию раз в неделю).
MAILTO=""
$CRON_SCHEDULE root $PY $UPD_BASE/scripts/update_version.py --www $INSTALL_DIR --major-policy $MAJOR_POLICY --jitter 1800 --reload-cmd "$RELOAD_CMD" >> /var/log/nc-stub-version.log 2>&1
CRON
    chmod 644 "$CRON_FILE"
else
    info "автообновление версии не включено"
    if [ -f /etc/cron.d/nc-stub-version ]; then
        echo "    /etc/cron.d/nc-stub-version с прошлой установки оставлен как есть"
    fi
fi

SCHEME="https"; [ "$HTTP_ONLY" = "1" ] && SCHEME="http"
echo
info "готово."
echo "    Адрес:        $SCHEME://$DOMAIN/"
echo "    Статика:      $INSTALL_DIR"
echo "    Конфиг:       $CONF_OUT"
echo "    Cookie сессии: $SESSNAME"

# ---------- 7. опционально: coturn как прикрытие (decoy TURN на 3478) ----------
# Ставим НАСТОЯЩИЙ coturn, но без клиентов: он отвечает на STUN/TURN-пробы и выглядит
# правдоподобным UDP-сервисом на хосте. Релей фактически не используется, релей-порты
# в фаервол НЕ выносятся. Включение: WITH_COTURN=1 — поставить без вопроса; =0 — пропустить;
# иначе (интерактивный запуск) — спросить [y/N].
# IP основного интерфейса (того, через который идёт маршрут по умолчанию).
# 1) iproute2, если есть; 2) без внешних утилит — /proc/net/route + /proc/net/fib_trie;
# не определён — пусто (coturn тогда слушает все интерфейсы).
detect_wan_ip() {
    local r=""
    if command -v ip >/dev/null 2>&1; then
        r="$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)" || r=""
        [ -n "$r" ] && { echo "$r"; return 0; }
    fi
    [ -r /proc/net/route ] && [ -r /proc/net/fib_trie ] || return 0
    awk '
        function h2d(h,   i, v) { v = 0; h = toupper(h); for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789ABCDEF", substr(h, i, 1)) - 1; return v }
        function le(h, o) { o[1] = h2d(substr(h, 7, 2)); o[2] = h2d(substr(h, 5, 2)); o[3] = h2d(substr(h, 3, 2)); o[4] = h2d(substr(h, 1, 2)) }
        function insub(ip, net, mask,   a, n, m, i) {   # ip — a.b.c.d; net/mask — hex из /proc/net/route
            split(ip, a, "."); le(net, n); le(mask, m)
            for (i = 1; i <= 4; i++) if (a[i] - a[i] % (256 - m[i]) != n[i]) return 0
            return 1
        }
        FNR == NR {   # /proc/net/route
            if (FNR == 1) next
            if ($2 == "00000000" && $8 == "00000000") { if (defif == "") defif = $1; next }
            nr++; rif[nr] = $1; rnet[nr] = $2; rmask[nr] = $8; next
        }
        $1 == "|--" { last = $2; next }   # /proc/net/fib_trie: адрес, ниже — его тип
        /\/32 host LOCAL/ { if (last !~ /^127\./ && !(last in seen)) { seen[last] = 1; nl++; loc[nl] = last } }
        END {
            if (defif == "") exit
            # адрес из подсети интерфейса маршрута по умолчанию
            for (i = 1; i <= nl; i++) for (r = 1; r <= nr; r++)
                if (rif[r] == defif && rmask[r] != "FFFFFFFF" && insub(loc[i], rnet[r], rmask[r])) { print loc[i]; exit }
            # подсети нет (напр. /32 с onlink-шлюзом): единственный адрес вне подсетей других интерфейсов
            for (i = 1; i <= nl; i++) {
                other = 0
                for (r = 1; r <= nr; r++) if (rif[r] != defif && insub(loc[i], rnet[r], rmask[r])) other = 1
                if (!other) { cnt++; cand = loc[i] }
            }
            if (cnt == 1) print cand
        }' /proc/net/route /proc/net/fib_trie
}

install_coturn() {
    command -v apt-get >/dev/null 2>&1 || { echo "coturn: нет apt-get — поставьте пакет 'coturn' вручную" >&2; return 0; }

    # IP основного (WAN) интерфейса — на него вешаем листенер
    local wan_ip="${COTURN_LISTEN_IP:-}"
    [ -n "$wan_ip" ] || wan_ip="$(detect_wan_ip)" || true
    [ -n "$wan_ip" ] || info "IP основного интерфейса не определён — coturn будет слушать все интерфейсы (задать: COTURN_LISTEN_IP)"

    # секрет аутентификации — случайный, наружу не отдаётся (клиентов нет)
    local secret
    secret="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"

    # Число рабочих потоков. Без relay-threads coturn берёт число НАСТРОЕННЫХ процессоров ядра
    # (на VPS бывает 240 при одном онлайн), запускает до 128 потоков и открывает по сокету udp и tcp
    # на каждый. Берём число ядер онлайн (nproc), от 1 до 4: для прикрытия этого достаточно.
    local relay_threads
    relay_threads="$(nproc 2>/dev/null || echo 1)"
    [ "$relay_threads" -ge 1 ] 2>/dev/null || relay_threads=1
    [ "$relay_threads" -le 4 ] || relay_threads=4

    info "пишу /etc/turnserver.conf (3478, без TLS/DTLS, auth, релей закрыт, потоков $relay_threads; listen ${wan_ip:-все})"
    {
        echo "# coturn как прикрытие (decoy). Сгенерирован install.sh Nextcloud-заглушки."
        echo "# Клиентов нет: сервис отвечает на пробы, но реально ничего не релеит."
        echo "listening-port=3478"
        if [ -n "$wan_ip" ]; then
            echo "listening-ip=$wan_ip"
            echo "external-ip=$wan_ip"
        fi
        echo "realm=$DOMAIN"
        echo "server-name=$DOMAIN"
        echo "fingerprint"
        echo "use-auth-secret"
        echo "static-auth-secret=$secret"
        echo
        echo "# TLS/DTLS-листенер не поднимаем (порты 5349/443 остаются свободны под xray/awg)"
        echo "no-tls"
        echo "no-dtls"
        echo
        echo "# потоки: иначе coturn берёт число настроенных (не онлайн) процессоров, на ВМ это сотни сокетов"
        echo "relay-threads=$relay_threads"
        echo
        echo "# релей не используется; узкий диапазон, в ufw НЕ открывается (клиентов нет)"
        echo "min-port=49152"
        echo "max-port=49153"
        echo
        echo "# не быть открытым релеем / не ходить во внутренние сети (defense-in-depth)"
        echo "no-multicast-peers"
        echo "no-cli"
        echo "denied-peer-ip=0.0.0.0-0.255.255.255"
        echo "denied-peer-ip=10.0.0.0-10.255.255.255"
        echo "denied-peer-ip=100.64.0.0-100.127.255.255"
        echo "denied-peer-ip=127.0.0.0-127.255.255.255"
        echo "denied-peer-ip=169.254.0.0-169.254.255.255"
        echo "denied-peer-ip=172.16.0.0-172.31.255.255"
        echo "denied-peer-ip=192.168.0.0-192.168.255.255"
        echo "denied-peer-ip=::1"
        echo "denied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"
        echo "denied-peer-ip=fe80::-fe80::ffff:ffff:ffff:ffff"
    } > /etc/turnserver.conf
    chmod 640 /etc/turnserver.conf
    # пакет ставим ПОСЛЕ записи конфига и сохраняем наш (--force-confold): служба при автостарте
    # из пакета сразу работает на нём, штатный конфиг (без аутентификации) не применяется ни на миг
    info "ставлю coturn (apt)"
    if ! { apt_get update -y && apt_get install -y -o Dpkg::Options::=--force-confold coturn; }; then
        echo "coturn: apt-установка не удалась — пропускаю" >&2; return 0
    fi
    if ! grep -q 'Сгенерирован install.sh Nextcloud-заглушки' /etc/turnserver.conf; then
        systemctl stop coturn >/dev/null 2>&1 || true
        die "coturn: пакет заменил /etc/turnserver.conf — служба остановлена, проверьте конфиг"
    fi
    if getent group turnserver >/dev/null 2>&1; then chgrp turnserver /etc/turnserver.conf; fi

    # sysv-init: демон включается в /etc/default/coturn (под systemd не используется)
    if [ -f /etc/default/coturn ]; then
        if grep -q 'TURNSERVER_ENABLED' /etc/default/coturn; then
            sed -i 's/^#*[[:space:]]*TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' /etc/default/coturn
        else
            echo "TURNSERVER_ENABLED=1" >> /etc/default/coturn
        fi
    fi
    local active=0
    if [ -d /run/systemd/system ]; then   # systemd запущен
        systemctl enable coturn >/dev/null 2>&1 || true
        systemctl restart coturn >/dev/null 2>&1 || true
        sleep 1
        if systemctl is-active --quiet coturn; then active=1; fi
    fi

    # ufw: открыть ТОЛЬКО 3478 (udp+tcp) для проб; релей-порты НЕ трогаем
    if command -v ufw >/dev/null 2>&1; then
        ufw allow 3478/udp >/dev/null 2>&1 || true
        ufw allow 3478/tcp >/dev/null 2>&1 || true
        info "ufw: разрешён 3478/udp и 3478/tcp (релей-диапазон НЕ открывался)"
    else
        info "ufw не найден — при использовании фаервола открой 3478/udp и 3478/tcp вручную"
    fi

    echo
    if [ "$active" = "1" ]; then
        info "coturn (прикрытие) запущен: ${wan_ip:-все интерфейсы}:3478 udp+tcp, релей закрыт, TLS выключен."
    elif [ -d /run/systemd/system ]; then
        echo "ВНИМАНИЕ: служба coturn не запустилась — смотри: systemctl status coturn; journalctl -u coturn" >&2
    else
        echo "ВНИМАНИЕ: systemd не запущен — coturn установлен и настроен, но не запущен (turnserver -c /etc/turnserver.conf)" >&2
    fi
}

maybe_install_coturn() {
    echo
    if ask_yes "$WITH_COTURN" "Добавить coturn как прикрытие (decoy TURN на 3478/udp+tcp)?"; then
        install_coturn
    else
        info "coturn пропущен (поставить: WITH_COTURN=yes либо ответь 'y' на вопрос)"
    fi
}

maybe_install_coturn
