# Immich-заглушка (статическая имитация)

Статический сайт на nginx, который для внешнего наблюдателя (сканеры, боты,
автоматические проверки) выглядит как настоящий self-hosted **Immich**, но не является
Immich и ничего не хранит. Любая попытка входа заканчивается ответом
«Incorrect email or password». Бэкенда, БД и реальной аутентификации нет —
только nginx + статические файлы.

Введённые в форму данные **нигде не читаются и не сохраняются** — отдаётся только
штатный ответ сервиса.

Поведение снято со снимка эталонного Immich **v3.2.4** (локальный Docker).

## Что имитируется

- **Страница входа** `/auth/login` и `/` — реальный SPA-шелл Immich (SvelteKit),
  со всеми ассетами `/_app/immutable/*`, favicon-набором, `manifest.json`,
  `service-worker.js`, `/custom.css`.
- **Неудачный вход**: `POST /api/auth/login` → `401 {"message":"Incorrect email or password"}`.
- **Служебные эндпойнты**, по которым распознают Immich:
  - `GET /api/server/version` → `{"major":3,"minor":2,"patch":4,"prerelease":null}`
  - `GET /api/server/ping` → `{"res":"pong"}`
  - `GET /api/server/config`, `/features`, `/version-history`, `/media-types`
  - `GET /.well-known/immich` → `{"api":{"endpoint":"/api"}}` (сильный маркер)
  - старое дерево `/api/server-info/*` и неизвестные `/api/*` → `404 {"message":"Cannot <METHOD> <path>"}`
- **Заголовки** как у эталона: `X-Powered-By: Express` на всём; на API-JSON ещё
  `X-Correlation-ID` (8 симв., из `$request_id`) и `Vary: Accept-Encoding`;
  на `/` — `Cache-Control: no-store`; на `/_app/immutable/*` — `immutable`-кэш.
  CORS не шлётся (как у реального v3.2.4).
- `favicon.ico` отдаётся побайтово — Shodan-favicon-hash совпадает с реальным Immich.

## Структура

```
immich-stub/
  nginx/
    immich-stub.conf             # server-блок (плейсхолдеры подставляет install.sh)
    snippets/
      imstub_maps.conf           # map для X-Correlation-ID
      imstub_hdr_common.conf     # X-Powered-By на все ответы (вкл. статику)
      imstub_hdr_api.conf        # заголовки API/JSON-ответов
      imstub_locations.conf      # вся маршрутизация
  www/                           # статика Immich (snapshot web-root) + _svc/ (тела)
  scripts/install.sh             # установка на сервер (без cron)
  VERSION                        # имитируемая версия (3.2.4)
```

## Установка

На сервере (Debian/Ubuntu с nginx), от root, из каталога `immich-stub`:

```bash
sudo DOMAIN=photos.example.com \
     SSL_CERT=/etc/letsencrypt/live/photos.example.com/fullchain.pem \
     SSL_KEY=/etc/letsencrypt/live/photos.example.com/privkey.pem \
     bash scripts/install.sh
```

Скрипт:
1. проверяет зависимости (nginx, sed, find, xargs, cp, ln) и предлагает поставить
   недостающее через apt;
2. проверяет конфликт по домену/порту через `nginx -T` — чужой server-блок с тем же
   `server_name` на том же порту (чужие конфиги не трогает; обход — `FORCE=1`);
3. копирует статику, подставляет домен/пути, включает сайт, `nginx -t` и reload.

Автообновления версии/cron нет — версия зафиксирована в `www/_svc`.

Переменные (полный список — `bash scripts/install.sh --help`):

| Переменная | Назначение |
|---|---|
| `DOMAIN` | имя сайта (`server_name`), обязательно |
| `SSL_CERT`, `SSL_KEY` | сертификат и ключ (не нужны при `HTTP_ONLY=1`) |
| `LISTEN_ADDR` | адрес прослушивания, напр. `127.0.0.1` (за фронт-прокси); пусто — все интерфейсы |
| `PORT` | порт; по умолчанию 443 (TLS) или 80 (`HTTP_ONLY`). `HTTP_PORT` — старый алиас |
| `HTTP_ONLY=1` | plain HTTP без TLS (для локальных проверок) |
| `INSTALL_DIR` | куда положить статику (по умолчанию `/var/www/immich-stub/www`) |
| `ACCEPT_INSTALL_UTIL=yes` | ставить недостающие пакеты без вопроса (без ключа — вопрос `[y/N]`, без терминала — стоп) |
| `WITH_ALL=yes` | всё дополнительное без вопросов (сейчас = `ACCEPT_INSTALL_UTIL=yes`); `FORCE` не включает |
| `FORCE=1` | продолжить, несмотря на конфликт домена/порта |
| `DISABLE_DEFAULT_SITE=1` | отключить дефолтный сайт nginx |
| `RELOAD_CMD` | команда перезагрузки (по умолчанию `systemctl reload nginx`) |

Значения «да» принимаются в любом регистре: `1`, `y`, `yes`, `да`.

## Проверка после установки

```bash
curl -s  https://photos.example.com/api/server/version
curl -s  https://photos.example.com/.well-known/immich
curl -sI https://photos.example.com/
curl -s -X POST https://photos.example.com/api/auth/login \
     -H 'Content-Type: application/json' -d '{"email":"x@x.io","password":"x"}'
```

## Локальный тест (HTTP, без сертификата)

```bash
docker run -d --name imtest -p 8080:80 -v "$PWD:/src:ro" nginx:stable
docker exec imtest rm -f /etc/nginx/conf.d/default.conf
docker exec -e DOMAIN=localhost -e HTTP_ONLY=1 -e PORT=80 \
  -e RELOAD_CMD='nginx -s reload' imtest bash /src/scripts/install.sh
curl -s http://localhost:8080/api/server/version
```

## Ограничения

- Логин — клиентский SPA; заглушка реализует только провал `POST /api/auth/login`.
  Полноценный вход невозможен (бэкенда нет) — это и требуется.
- Версия зафиксирована снимком (3.2.4). Чтобы обновить — снять свежий снимок с
  Docker-эталона и заменить `www/` + `www/_svc/*.json`.
- Глубокие аутентифицированные вызовы API не проходят (их и не делает сканер —
  он смотрит version/ping/config, `.well-known`, заголовки, страницу входа, favicon).
