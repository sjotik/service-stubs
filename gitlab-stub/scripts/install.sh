#!/usr/bin/env bash
# =====================================================================
#  Установка GitLab-заглушки на сервер с nginx (Debian/Ubuntu layout).
#  Запускать от root на целевом сервере из каталога gitlab-stub.
#  Поведение снято со снимка эталонного GitLab CE 19.6.2 (локальный Docker).
#
#  Настройка через переменные окружения (полный список — --help):
#    DOMAIN       — имя сайта (server_name), напр. git.example.com   [обязательно]
#    SSL_CERT     — путь к fullchain сертификату   (не нужен при HTTP_ONLY=1)
#    SSL_KEY      — путь к приватному ключу         (не нужен при HTTP_ONLY=1)
#    LISTEN_ADDR / PORT — адрес и порт прослушивания (напр. 127.0.0.1 / 8443)
#    INSTALL_DIR  — куда положить статику   (по умолчанию /var/www/gitlab-stub/www)
#    HTTP_ONLY    — 1: обслуживать по обычному HTTP без TLS (для локальных проверок)
#    ACCEPT_INSTALL_UTIL — yes: ставить недостающие пакеты через apt без вопроса
#                  (без ключа — вопрос [y/N] в интерактиве, иначе стоп)
#    WITH_ALL    — yes: всё дополнительное без вопросов (подробнее: --help)
#    FORCE        — 1: игнорировать обнаруженный конфликт по домену/порту (на свой риск)
#    DISABLE_DEFAULT_SITE — 1: отключить дефолтный сайт nginx (по умолчанию 0)
#    RELOAD_CMD   — команда перезагрузки (по умолчанию systemctl reload nginx)
#
#  Прод (TLS):
#    sudo DOMAIN=git.example.com \
#         SSL_CERT=/etc/letsencrypt/live/git.example.com/fullchain.pem \
#         SSL_KEY=/etc/letsencrypt/live/git.example.com/privkey.pem \
#         bash scripts/install.sh
#  Локально по HTTP:
#    sudo DOMAIN=localhost HTTP_ONLY=1 PORT=8080 bash scripts/install.sh
# =====================================================================
set -euo pipefail

usage() { cat <<'USAGE'
Установка GitLab-заглушки на nginx. Параметры передаются переменными окружения.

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
  INSTALL_DIR  куда положить статику (по умолчанию /var/www/gitlab-stub/www).
  ACCEPT_INSTALL_UTIL=yes  ставить недостающие пакеты (nginx, утилиты) через apt без вопроса.
               Без ключа — спросит [y/N] при интерактивном запуске, иначе стоп.
  FORCE=1               игнорировать конфликт по домену/порту.
  WITH_ALL=yes          всё дополнительное без вопросов (сейчас = ACCEPT_INSTALL_UTIL=yes).
                        FORCE не включает.
  DISABLE_DEFAULT_SITE=1  отключить дефолтный сайт nginx.
  RELOAD_CMD   команда перезагрузки (по умолчанию: systemctl reload nginx).

ПРИМЕРЫ:
  # standalone TLS на :443 (+ редирект с :80)
  sudo DOMAIN=git.example.com SSL_CERT=/…/fullchain.pem SSL_KEY=/…/privkey.pem bash scripts/install.sh
  # за xray (SNI-passthrough): свой серт на loopback-порту
  sudo DOMAIN=git.example.com SSL_CERT=/…/fullchain.pem SSL_KEY=/…/privkey.pem \
       LISTEN_ADDR=127.0.0.1 PORT=8443 bash scripts/install.sh
  # локальный тест без TLS
  sudo DOMAIN=localhost HTTP_ONLY=1 PORT=8080 bash scripts/install.sh
USAGE
}
case "${1:-}" in -h|--help|help) usage; exit 0;; esac

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # каталог gitlab-stub

DOMAIN="${DOMAIN:-}"
SSL_CERT="${SSL_CERT:-}"
SSL_KEY="${SSL_KEY:-}"
INSTALL_DIR="${INSTALL_DIR:-/var/www/gitlab-stub/www}"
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
CONF_NAME="gitlab-stub.conf"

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
[ -n "$DOMAIN" ] || die "не задан DOMAIN (напр. DOMAIN=git.example.com)"
[ -d "$SRC/www" ] && [ -f "$SRC/nginx/$CONF_NAME" ] \
    || die "каталог gitlab-stub повреждён: нет www/ или nginx/$CONF_NAME"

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
            cp|ln|head|tr|od|base64|touch|sha256sum) p=coreutils ;;
            awk)              p=mawk ;;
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
ensure_deps nginx sed find xargs cp ln head tr od awk base64 touch sha256sum openssl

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
LOC_SNIPPET="glstub_locations.conf"
MAPS_SNIPPET="glstub_maps.conf"
if [ "$HTTP_ONLY" = "1" ]; then
    LISTEN_PORT="${PORT:-${HTTP_PORT:-80}}"; SSL_SFX=""
else
    LISTEN_PORT="${PORT:-443}"; SSL_SFX=" ssl"
fi
# HTTP/2 (как у GitLab): nginx >= 1.25.1 — директива «http2 on», старее — флаг в listen
NGX_VER="$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p')"
H2_DIRECTIVE=""
if [ "$HTTP_ONLY" != "1" ]; then
    if [ "$(printf '%s\n1.25.1\n' "$NGX_VER" | sort -V | head -1)" = "1.25.1" ]; then H2_DIRECTIVE="    http2 on;"
    else SSL_SFX=" ssl http2"; fi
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
# даты файлов как в релизе GitLab (-> такой же Last-Modified); git их не хранит
while read -r ts f; do
    [ -e "$INSTALL_DIR/$f" ] && touch -d "@$ts" "$INSTALL_DIR/$f"
done < "$SRC/www/_svc/mtimes.txt"

# ---------- 2. сниппеты ----------
info "устанавливаю сниппеты в $NGINX_ETC/snippets"
mkdir -p "$NGINX_ETC/snippets"
cp "$SRC"/nginx/snippets/*.conf "$NGINX_ETC/snippets/"
SN="$NGINX_ETC/snippets"
sed -i "s/GLSTUB_ROOT/$(esc "$INSTALL_DIR")/g" "$SN/glstub_locations.conf"
sed -i "s/GLSTUB_DOMAIN/$(esc "$DOMAIN")/g" "$SN/glstub_locations.conf" "$SN/glstub_maps.conf" "$SN/glstub_responses.conf" "$SN/glstub_vars.conf"

# ULID (X-Request-Id): 6 старших символов времени — от момента установки
ULID_ALPHA="0123456789ABCDEFGHJKMNPQRSTVWXYZ"
ms=$(( $(date +%s) * 1000 )); ulid=""
for _ in 1 2 3 4 5 6 7 8 9 10; do ulid="${ULID_ALPHA:$(( ms % 32 )):1}$ulid"; ms=$(( ms / 32 )); done
sed -i "s/GLSTUB_ULID6/${ulid:0:6}/" "$SN/glstub_maps.conf"

# пулы случайных значений (свои на каждом сервере): 256 строк «"xx" "значение";»
info "генерирую пулы токенов/идентификаторов"
gen_pool() {   # $1 файл, $2 алфавит, $3 длина
    awk -v seed="$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')" -v a="$2" -v n="$3" 'BEGIN {
        srand(seed); L = length(a)
        for (i = 0; i < 256; i++) { v = ""; for (j = 0; j < n; j++) v = v substr(a, int(rand() * L) + 1, 1); printf "\"%02x\" \"%s\";\n", i, v }
    }' > "$1"
}
gen_rt() {     # $1 файл, $2..$3 диапазон секунд (X-Runtime)
    awk -v seed="$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')" -v lo="$2" -v hi="$3" 'BEGIN {
        srand(seed); for (i = 0; i < 256; i++) printf "\"%02x\" \"%.6f\";\n", i, lo + (hi - lo) * rand() * rand()
    }' > "$1"
}
B64U="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
gen_pool "$SN/glstub_pool_t43a.map" "$B64U" 43
gen_pool "$SN/glstub_pool_t43b.map" "$B64U" 43
gen_pool "$SN/glstub_pool_u8a.map"  "$ULID_ALPHA" 8
gen_pool "$SN/glstub_pool_u8b.map"  "$ULID_ALPHA" 8
gen_pool "$SN/glstub_pool_h16a.map" "0123456789abcdef" 16
gen_pool "$SN/glstub_pool_h16b.map" "0123456789abcdef" 16
gen_rt   "$SN/glstub_pool_rt_page.map"  0.060 0.420
gen_rt   "$SN/glstub_pool_rt_fast.map"  0.008 0.090
gen_rt   "$SN/glstub_pool_rt_login.map" 0.900 1.900

# JWKS (/oauth/discovery/keys): свои RSA-ключи 4096 и 2048 бит, kid — отпечаток RFC 7638.
# Публикуется только открытая часть; закрытые ключи не сохраняются.
info "генерирую ключи JWKS"
b64u() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
jwk() {        # $1 — длина ключа в битах
    local nb=$(( $1 / 8 )) n kid
    n="$(openssl genrsa "$1" 2>/dev/null | openssl rsa -pubout -outform DER 2>/dev/null | tail -c +34 | head -c "$nb" | b64u)"
    [ "${#n}" -ge $(( nb * 4 / 3 )) ] || die "не удалось сгенерировать RSA-ключ ($1 бит)"
    kid="$(printf '{"e":"AQAB","kty":"RSA","n":"%s"}' "$n" | openssl dgst -sha256 -binary | b64u)"
    printf '{"kty":"RSA","kid":"%s","e":"AQAB","n":"%s","use":"sig","alg":"RS256"}' "$kid" "$n"
}
JWKS="{\"keys\":[$(jwk 4096),$(jwk 2048)]}"
sed -i "s/GLSTUB_JWKS/$(esc "$JWKS")/" "$SN/glstub_responses.conf"
sed -i "s/GLSTUB_ETAG_oauth_keys/$(printf '%s' "$JWKS" | sha256sum | cut -c1-32)/" "$SN/glstub_responses.conf"

# слабые ETag ответов, тела которых содержат домен (Rack: первые 32 hex SHA-256 тела)
while read -r name; do
    [ -n "$name" ] || continue
    f="$INSTALL_DIR/_svc/$name.body"
    sed -i "s/GLSTUB_DOMAIN/$(esc "$DOMAIN")/g" "$f"
    et="$(sha256sum "$f" | cut -c1-32)"
    sed -i "s/GLSTUB_ETAG_$name/$et/" "$SN/glstub_responses.conf"
done < "$INSTALL_DIR/_svc/ETAG_LIST"

# переменных у заглушки много: если хеш переменных nginx не задан явно — расширяем его
# (иначе nginx -t выдаёт предупреждение «could not build optimal variables_hash»)
if ! nginx -T 2>/dev/null | awk '/^# configuration file /{own = ($4 ~ /glstub_/)} !own' | grep -q 'variables_hash_max_size'; then
    printf '\nvariables_hash_max_size 2048;\n' >> "$SN/glstub_maps.conf"
fi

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
        echo "    ssl_ciphers 'ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384';"
        echo "    ssl_prefer_server_ciphers off;"
        echo "    ssl_session_cache shared:GLSTUB_SSL:10m;"
        echo "    ssl_session_tickets off;"
        echo "    ssl_session_timeout 1d;"
        [ -n "$H2_DIRECTIVE" ] && echo "$H2_DIRECTIVE"
    fi
    echo "    client_max_body_size 0;"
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
echo "    Проверка: curl -sI $SCHEME://$DOMAIN$PORTSFX/users/sign_in"
