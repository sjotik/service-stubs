#!/usr/bin/env bash
# =====================================================================
#  Установка Home Assistant-заглушки на сервер с nginx (Debian/Ubuntu layout).
#  Запускать от root на целевом сервере из каталога home-assistant-stub.
#  Поведение снято со снимка эталонного Home Assistant 2026.9.4.
#
#  Настройка через переменные окружения:
#    DOMAIN       — имя сайта (server_name), напр. ha.example.com   [обязательно]
#    SSL_CERT     — путь к fullchain сертификату   (не нужен при HTTP_ONLY=1)
#    SSL_KEY      — путь к приватному ключу         (не нужен при HTTP_ONLY=1)
#    INSTALL_DIR  — куда положить статику   (по умолчанию /var/www/home-assistant-stub/www)
#    HTTP_ONLY    — 1: обслуживать по обычному HTTP без TLS (для локальных проверок)
#    HTTP_PORT    — порт для HTTP_ONLY (по умолчанию 80)
#    ACCEPT_INSTALL_UTIL — yes: ставить недостающие пакеты через apt без вопроса
#                  (без ключа — вопрос [y/N] в интерактиве, иначе стоп)
#    WITH_ALL    — yes: всё дополнительное без вопросов (подробнее: --help)
#    FORCE        — 1: игнорировать обнаруженный конфликт по домену/порту (на свой риск)
#    DISABLE_DEFAULT_SITE — 1: отключить дефолтный сайт nginx (по умолчанию 0)
#    RELOAD_CMD   — команда перезагрузки (по умолчанию systemctl reload nginx)
#
#  Прод (TLS):
#    sudo DOMAIN=ha.example.com \
#         SSL_CERT=/etc/letsencrypt/live/ha.example.com/fullchain.pem \
#         SSL_KEY=/etc/letsencrypt/live/ha.example.com/privkey.pem \
#         bash scripts/install.sh
#  Локально по HTTP:
#    sudo DOMAIN=localhost HTTP_ONLY=1 HTTP_PORT=8080 bash scripts/install.sh
# =====================================================================
set -euo pipefail

usage() { cat <<'USAGE'
Установка Home Assistant-заглушки на nginx. Параметры передаются переменными окружения.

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
  INSTALL_DIR  куда положить статику (по умолчанию /var/www/home-assistant-stub/www).
  ACCEPT_INSTALL_UTIL=yes  ставить недостающие пакеты (nginx, утилиты) через apt без вопроса.
               Без ключа — спросит [y/N] при интерактивном запуске, иначе стоп.
  FORCE=1               игнорировать конфликт по домену/порту.
  WITH_ALL=yes          всё дополнительное без вопросов (сейчас = ACCEPT_INSTALL_UTIL=yes).
                        FORCE не включает.
  DISABLE_DEFAULT_SITE=1  отключить дефолтный сайт nginx.
  RELOAD_CMD   команда перезагрузки (по умолчанию: systemctl reload nginx).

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

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # каталог home-assistant-stub

DOMAIN="${DOMAIN:-}"
SSL_CERT="${SSL_CERT:-}"
SSL_KEY="${SSL_KEY:-}"
INSTALL_DIR="${INSTALL_DIR:-/var/www/home-assistant-stub/www}"
NGINX_ETC="${NGINX_ETC:-/etc/nginx}"
HTTP_ONLY="${HTTP_ONLY:-0}"
HTTP_PORT="${HTTP_PORT:-80}"
LISTEN_ADDR="${LISTEN_ADDR:-}"   # адрес прослушивания в HTTP_ONLY: напр. 127.0.0.1 (loopback); пусто=все интерфейсы
ACCEPT_INSTALL_UTIL="${ACCEPT_INSTALL_UTIL:-}"
WITH_ALL="${WITH_ALL:-}"
# «да» в любом регистре: 1, y, yes, да
is_yes() { case "$1" in 1|[yY]|[yY][eE][sS]|да|Да|ДА) return 0 ;; *) return 1 ;; esac; }
if is_yes "$WITH_ALL"; then   # всё дополнительное без вопросов; явно заданный ключ важнее
    : "${ACCEPT_INSTALL_UTIL:=yes}"
fi
FORCE="${FORCE:-0}"
DISABLE_DEFAULT_SITE="${DISABLE_DEFAULT_SITE:-0}"
RELOAD_CMD="${RELOAD_CMD:-systemctl reload nginx}"
CONF_NAME="home-assistant-stub.conf"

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

# ---------- preflight ----------
[ "$(id -u)" = "0" ] || die "запустите от root (sudo)"
[ -n "$DOMAIN" ] || die "не задан DOMAIN (напр. DOMAIN=ha.example.com)"
[ -d "$SRC/www" ] && [ -f "$SRC/nginx/$CONF_NAME" ] \
    || die "каталог home-assistant-stub повреждён: нет www/ или nginx/$CONF_NAME"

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
ensure_deps nginx sed find xargs cp ln

# текущий конфиг рабочий?
nginx -t >/dev/null 2>&1 || echo "ВНИМАНИЕ: текущий 'nginx -t' уже возвращает ошибку — проверьте существующий конфиг"

# TLS: сертификат и ключ
if [ "$HTTP_ONLY" != "1" ]; then
    [ -n "$SSL_CERT" ] || die "не задан SSL_CERT (путь к fullchain), либо HTTP_ONLY=1 для локального теста"
    [ -n "$SSL_KEY" ]  || die "не задан SSL_KEY (путь к приватному ключу)"
    { [ -f "$SSL_CERT" ] && [ -f "$SSL_KEY" ]; } || die "сертификат/ключ не найдены: SSL_CERT=$SSL_CERT SSL_KEY=$SSL_KEY"
fi

# режим/порт/ssl: TLS -> :443 ssl (дефолт); HTTP_ONLY -> :80 без ssl.
# PORT задаёт порт прослушивания; HTTP_PORT — старый алиас (только HTTP_ONLY).
# LISTEN_ADDR (напр. 127.0.0.1) -> слушать только этот адрес (loopback под фронт-прокси/xray),
# пусто -> все интерфейсы (v4+v6).
LOC_SNIPPET="hastub_locations.conf"
MAPS_SNIPPET=""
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

# ---------- 2. сниппеты ----------
info "устанавливаю сниппеты в $NGINX_ETC/snippets"
mkdir -p "$NGINX_ETC/snippets"
cp "$SRC"/nginx/snippets/*.conf "$NGINX_ETC/snippets/"
sed -i "s/HASTUB_ROOT/$(esc "$INSTALL_DIR")/g" "$NGINX_ETC/snippets/hastub_locations.conf"

# ---------- 3. конфиг сайта ----------
CONF_OUT="$NGINX_ETC/sites-available/$CONF_NAME"
if [ ! -d "$NGINX_ETC/sites-available" ]; then
    CONF_OUT="$NGINX_ETC/conf.d/$CONF_NAME"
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

# симлинк в sites-enabled (Debian), идемпотентно
if [ -d "$NGINX_ETC/sites-enabled" ]; then
    ln -sf "$CONF_OUT" "$NGINX_ETC/sites-enabled/$CONF_NAME"
fi

# опционально отключить дефолтный сайт
if [ "$DISABLE_DEFAULT_SITE" = "1" ]; then
    for d in "$NGINX_ETC/sites-enabled/default" "$NGINX_ETC/conf.d/default.conf"; do
        [ -e "$d" ] && { rm -f "$d"; info "отключён дефолтный сайт: $d"; }
    done
fi

# ---------- 4. права ----------
if id www-data >/dev/null 2>&1; then chown -R www-data:www-data "$INSTALL_DIR" || true; fi

# ---------- 5. проверка и перезагрузка ----------
info "проверяю конфиг (nginx -t)"
if ! nginx -t; then
    # не оставляем битый сайт включённым
    [ -L "$NGINX_ETC/sites-enabled/$CONF_NAME" ] && rm -f "$NGINX_ETC/sites-enabled/$CONF_NAME"
    # conf.d-layout: файл подключается автоматически — отодвигаем, чтобы nginx снова стал валидным
    BAD="$CONF_OUT"
    case "$CONF_OUT" in */conf.d/*) mv -f "$CONF_OUT" "$CONF_OUT.bad" && BAD="$CONF_OUT.bad";; esac
    die "nginx -t не прошёл — сайт не включён, конфиг сохранён в $BAD для разбора"
fi
info "перезагружаю nginx"
$RELOAD_CMD

SCHEME="https"; [ "$HTTP_ONLY" = "1" ] && SCHEME="http"
PORTSFX=""; { [ "$HTTP_ONLY" = "1" ] && [ "$HTTP_PORT" != "80" ]; } && PORTSFX=":$HTTP_PORT"
echo
info "готово."
echo "    Адрес:    $SCHEME://$DOMAIN$PORTSFX/"
echo "    Статика:  $INSTALL_DIR"
echo "    Конфиг:   $CONF_OUT"
echo "    Проверка: curl -s $SCHEME://$DOMAIN$PORTSFX/auth/providers"
