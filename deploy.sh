#!/usr/bin/env bash
# =====================================================================
#  Раскатка одной заглушки из релизов репозитория sjotik/service-stubs.
#  Скрипт сам скачивает нужный архив, распаковывает и запускает install.sh.
#
#  Использование (на сервере, от root):
#    sudo TOKEN=<pat> DOMAIN=cloud.example.ru \
#         SSL_CERT=/etc/letsencrypt/live/cloud.example.ru/fullchain.pem \
#         SSL_KEY=/etc/letsencrypt/live/cloud.example.ru/privkey.pem \
#         bash deploy.sh immich
#
#    <сервис>: immich | jellyfin | nextcloud | home-assistant
#    TOKEN  — fine-grained PAT с доступом Contents: read на приватный репозиторий.
#    REF    — какой релиз брать: latest (по умолчанию) или тег, напр. v2026.10.06.
#
#  Локальный тест без TLS:
#    sudo TOKEN=<pat> DOMAIN=localhost HTTP_ONLY=1 HTTP_PORT=8080 bash deploy.sh immich
#
#  За фронт-прокси (xray/3x-ui, SNI-passthrough), свой серт на loopback-порту:
#    sudo TOKEN=<pat> DOMAIN=photos.example.com SSL_CERT=/…/fullchain.pem SSL_KEY=/…/privkey.pem \
#         LISTEN_ADDR=127.0.0.1 PORT=8443 bash deploy.sh immich
# =====================================================================
set -euo pipefail

usage() { cat <<'USAGE'
deploy.sh — скачать заглушку <service> из релиза sjotik/service-stubs и установить её.

Использование (от root):
  sudo TOKEN=<pat> DOMAIN=... [SSL_CERT=... SSL_KEY=...] [LISTEN_ADDR=... PORT=...] bash deploy.sh <service>

Аргумент (ОБЯЗАТЕЛЕН):
  <service>    immich | jellyfin | nextcloud | home-assistant

ОБЯЗАТЕЛЬНЫЕ переменные:
  TOKEN        fine-grained GitHub PAT (Contents: read на приватный репозиторий)
  DOMAIN       имя сайта (server_name)
  SSL_CERT     fullchain-сертификат   (обязателен, кроме HTTP_ONLY=1)
  SSL_KEY      приватный ключ          (обязателен, кроме HTTP_ONLY=1)

НЕОБЯЗАТЕЛЬНЫЕ:
  LISTEN_ADDR  адрес прослушивания (напр. 127.0.0.1); пусто = все интерфейсы
  PORT         порт (по умолчанию 443 TLS / 80 HTTP_ONLY)
  HTTP_ONLY=1  plain HTTP без TLS (SSL_* не нужны)
  ACCEPT_INSTALL_UTIL=yes  ставить недостающие пакеты без вопроса
  WITH_ALL=yes всё дополнительное без вопросов (FORCE не включает)
  FORCE=1      продолжить при конфликте домена/порта
  nextcloud:   WITH_AUTOUPDATE=yes|no, WITH_COTURN=yes|no, COTURN_LISTEN_IP
  REF          релиз: latest (по умолчанию) или тег, напр. v2026.10.16
  REPO         репозиторий (по умолчанию sjotik/service-stubs)
  (прочие переменные install.sh пробрасываются как есть: INSTALL_DIR, DISABLE_DEFAULT_SITE, ...;
   полный список — bash <service>-stub/scripts/install.sh --help)

ПРИМЕРЫ:
  # за xray (SNI-passthrough): свой серт на loopback-порту
  sudo TOKEN=<pat> DOMAIN=photos.example.com SSL_CERT=/…/fullchain.pem SSL_KEY=/…/privkey.pem \
       LISTEN_ADDR=127.0.0.1 PORT=8443 bash deploy.sh immich
  # standalone TLS на :443
  sudo TOKEN=<pat> DOMAIN=cloud.example.com SSL_CERT=/…/fullchain.pem SSL_KEY=/…/privkey.pem bash deploy.sh nextcloud
USAGE
}

REPO="${REPO:-sjotik/service-stubs}"
REF="${REF:-latest}"
SVC="${1:-}"

case "$SVC" in
    -h|--help|help) usage; exit 0 ;;
    immich|jellyfin|nextcloud|home-assistant) ;;
    *) echo "ОШИБКА: укажите сервис: immich | jellyfin | nextcloud | home-assistant" >&2; echo >&2; usage >&2; exit 1 ;;
esac
[ -n "${TOKEN:-}" ] || { echo "ОШИБКА: не задан TOKEN (fine-grained PAT, Contents: read на $REPO)" >&2; exit 1; }
command -v curl    >/dev/null || { echo "ОШИБКА: нет curl" >&2; exit 1; }
command -v python3 >/dev/null || { echo "ОШИБКА: нет python3 (нужен для разбора ответа GitHub API)" >&2; exit 1; }

NAME="${SVC}-stub"
ASSET="${NAME}.tar.gz"
API="https://api.github.com/repos/$REPO/releases"
REL_URL="$API/latest"; [ "$REF" != "latest" ] && REL_URL="$API/tags/$REF"

echo ">>> ищу релиз ($REF) и ассет $ASSET"
ASSET_API_URL="$(
    curl -fsSL -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" "$REL_URL" \
    | python3 -c "import json,sys
d=json.load(sys.stdin)
u=[a['url'] for a in d.get('assets',[]) if a['name']=='$ASSET']
print(u[0] if u else '')"
)"
[ -n "$ASSET_API_URL" ] || { echo "ОШИБКА: в релизе $REF нет ассета $ASSET" >&2; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
echo ">>> скачиваю $ASSET"
curl -fL -H "Authorization: Bearer $TOKEN" -H "Accept: application/octet-stream" "$ASSET_API_URL" -o "$TMP/$ASSET"
echo ">>> распаковываю"
tar xzf "$TMP/$ASSET" -C "$TMP"
[ -f "$TMP/$NAME/scripts/install.sh" ] || { echo "ОШИБКА: в архиве нет $NAME/scripts/install.sh" >&2; exit 1; }
echo ">>> запускаю $NAME/scripts/install.sh"
bash "$TMP/$NAME/scripts/install.sh"
