# GitLab-заглушка (статическая имитация)

Статический сайт на nginx, который для внешнего наблюдателя (сканеры, боты, автоматические
проверки) выглядит как настоящий self-hosted **GitLab Community Edition**, но не является GitLab
и ничего не хранит. Любая попытка входа заканчивается ответом «Invalid login or password.».
Бэкенда, БД и реальной аутентификации нет — только nginx + статические файлы.

Введённые в форму данные **нигде не читаются и не сохраняются** — отдаётся только штатный
ответ сервиса.

Поведение снято со снимка эталонного GitLab CE **19.6.2** (локальный Docker). Эмулируется
закрытый инстанс: регистрация выключена, публичных проектов нет.

## Что имитируется

- **Страница входа** `/users/sign_in` — реальная вёрстка GitLab (Vue), все ассеты страницы
  отдаются побайтово, с датами файлов как в релизе. Для анонимного посетителя `/` и закрытые
  разделы (`/explore`, `/help`, `/dashboard`, `/search`, пути проектов и групп и т.д.) ведут
  на вход теми же редиректами, что у GitLab.
- **Неудачный вход**: `POST /users/sign_in` с cookie сессии → 200, форма с ошибкой «Invalid login
  or password.»; без cookie (нет CSRF-сессии) → 422, как у GitLab.
- **Сброс пароля / подтверждение / разблокировка**: формы и уведомление «If your email address
  exists in our database…» после отправки.
- **Страница подстраивается под запрос так же, как GitLab**: браузер и платформа по `User-Agent`
  (класс страницы, данные клиента), полный или сокращённый набор настроек по `Accept`,
  маскированный referrer по `Referer`, `maximum-scale` для iOS, `rel="canonical"` для
  `/users/sign_in/`.
- **REST API v4**: `version`, `metadata`, `user` и др. → 401; `projects`, `groups` → пустые списки
  с заголовками пагинации; `users` → 403; неизвестное → 404; `/api/v3` → 410.
- **GraphQL** `/api/graphql`: `{__typename}`, ошибки разбора — как у GitLab (тело запроса nginx не
  читает: ответ выбирается по параметру `query` и длине тела).
- **OAuth/OIDC**: `/.well-known/openid-configuration`, `/.well-known/oauth-authorization-server`,
  `/oauth/discovery/keys` (свои RSA-ключи 4096/2048 бит генерируются при установке — открытая
  часть, `kid` по RFC 7638), `/oauth/token`, `/oauth/authorize`, `/.well-known/webfinger`.
- **git по HTTP** (`*.git/info/refs`, `git-upload-pack`, `git-receive-pack`, LFS) → 401
  `Basic realm="GitLab"`; container registry `/v2/` → 401.
- **Служебное**: `/-/manifest.json`, `/-/health|readiness|liveness|metrics` (404 для внешних),
  `/-/cable`, `/-/collect_events`, `/robots.txt`, страницы ошибок 404/422/500/502/503.
- **Заголовки и cookie как у GitLab**: набор и порядок по типу ответа (Rails, API, статика),
  `X-Request-Id`/`X-Gitlab-Meta` (ULID), `X-Runtime`, `_gitlab_session` (только если её ещё нет),
  `preferred_language`, слабые `ETag`. Редиректы — с хостом из `X-Forwarded-Host`/`Host`.
- **TLS и HTTP/2 — как у nginx в составе GitLab**: те же протоколы и шифры, порядок по клиенту,
  кеш сессий без tickets.
- `favicon` отдаётся побайтово — favicon-hash совпадает с настоящим GitLab.

Случайные значения (CSRF-токены, хвосты ULID, `X-Runtime`, `ETag` страниц) берутся из пулов,
которые `install.sh` генерирует на каждом сервере свои.

## Структура

```
gitlab-stub/
  nginx/
    gitlab-stub.conf             # справочный шаблон server-блока (итоговый пишет install.sh)
    snippets/
      glstub_maps.conf           # переменные: ULID, токены, хост, cookies, браузер, gon, Expires…
      glstub_vars.conf           # строки настроек страниц (полная/сокращённая) — по снимку
      glstub_responses.conf      # ответы эталона: коды, заголовки, тела (сгенерированы по снимку)
      glstub_locations.conf      # маршрутизация путей на ответы
  www/
    assets/                      # статика страниц (+ .gz), побайтово как в GitLab 19.6.2
    -/error-illustrations/       # иллюстрации страниц ошибок
    404.html 422.html 500.html 502.html 503.html deploy.html robots.txt apple-touch-icon.png
    _svc/                        # служебное: даты файлов, тела для ETag (наружу не отдаётся)
  scripts/install.sh             # установка на сервер
  VERSION                        # имитируемая версия (19.6.2)
```

## Установка

На сервере (Debian/Ubuntu с nginx), от root, из каталога `gitlab-stub`:

```bash
sudo DOMAIN=git.example.com \
     SSL_CERT=/etc/letsencrypt/live/git.example.com/fullchain.pem \
     SSL_KEY=/etc/letsencrypt/live/git.example.com/privkey.pem \
     bash scripts/install.sh
```

Скрипт:
1. проверяет зависимости (nginx, coreutils/findutils, awk, openssl) и предлагает поставить
   недостающее через apt;
2. проверяет конфликт по домену/порту через `nginx -T` — чужой server-блок с тем же
   `server_name` на том же порту (чужие конфиги не трогает; обход — `FORCE=1`);
3. копирует статику и выставляет даты файлов как в релизе GitLab;
4. ставит сниппеты, подставляет домен, генерирует пулы случайных значений и ключи JWKS;
5. пишет конфиг сайта (TLS-параметры и HTTP/2 — как у GitLab), включает сайт, `nginx -t` и reload.

Переменные (полный список — `bash scripts/install.sh --help`):

| Переменная | Назначение |
|---|---|
| `DOMAIN` | имя сайта (`server_name`), обязательно |
| `SSL_CERT`, `SSL_KEY` | сертификат и ключ (не нужны при `HTTP_ONLY=1`) |
| `LISTEN_ADDR` | адрес прослушивания, напр. `127.0.0.1` (за фронт-прокси); пусто — все интерфейсы |
| `PORT` | порт; по умолчанию 443 (TLS) или 80 (`HTTP_ONLY`). `HTTP_PORT` — старый алиас |
| `HTTP_ONLY=1` | plain HTTP без TLS (для локальных проверок) |
| `INSTALL_DIR` | куда положить статику (по умолчанию `/var/www/gitlab-stub/www`) |
| `ACCEPT_INSTALL_UTIL=yes` | ставить недостающие пакеты без вопроса (без ключа — вопрос `[y/N]`, без терминала — стоп) |
| `WITH_ALL=yes` | всё дополнительное без вопросов (сейчас = `ACCEPT_INSTALL_UTIL=yes`); `FORCE` не включает |
| `FORCE=1` | продолжить, несмотря на конфликт домена/порта |
| `DISABLE_DEFAULT_SITE=1` | отключить дефолтный сайт nginx |
| `RELOAD_CMD` | команда перезагрузки (по умолчанию `systemctl reload nginx`) |

Значения «да» принимаются в любом регистре: `1`, `y`, `yes`, `да`.

## Проверка после установки

```bash
curl -sI https://git.example.com/users/sign_in
curl -s  https://git.example.com/api/v4/version          # {"message":"401 Unauthorized"}
curl -s  https://git.example.com/.well-known/openid-configuration
git ls-remote https://git.example.com/group/project.git    # HTTP Basic: Access denied
```

## Локальный тест (HTTP, без сертификата)

```bash
docker run -d --name gltest -p 8088:80 -v "$PWD:/src:ro" nginx:stable
docker exec gltest rm -f /etc/nginx/conf.d/default.conf
docker exec -e DOMAIN=localhost -e HTTP_ONLY=1 -e PORT=80 -e ACCEPT_INSTALL_UTIL=yes \
  -e RELOAD_CMD='nginx -s reload' gltest bash /src/scripts/install.sh
curl -sI http://localhost:8088/users/sign_in
```

## Ограничения

- Пустые заголовки (`Content-Security-Policy:` и др.) nginx отправить не может — они
  отдаются со значением из одного пробела (клиенты по HTTP/1.1 его отбрасывают; браузеры
  принимают и по HTTP/2).
- Нет задержки ответа: настоящий GitLab отвечает на неудачный вход ~1–2 с (хеширование
  пароля), заглушка — сразу (`X-Runtime` при этом правдоподобный).
- `X-Request-Id` (ULID): старшие символы времени зафиксированы моментом установки, младшие
  меняются со временем; точное кодирование времени без njs недоступно.
- Тело запроса nginx не читает: GraphQL и `/oauth/token` выбирают ответ по `query`/длине тела;
  проверка с подстановкой случайных алиасов (`graphql-alias-batching`) не воспроизводится.
  Маскировка query-параметров в referrer не воспроизводится.
- У статики порядок `Last-Modified`/`Accept-Ranges` задаёт сам nginx; `.gz`-ассеты отдаются
  с `Content-Length`.
- Обмен ключами TLS `X25519MLKEM768` — как у GitLab — будет, если системный OpenSSL ≥ 3.5
  (Debian 13); на более старом OpenSSL — `X25519`.
- Версия зафиксирована снимком (19.6.2). Для обновления — снять свежий снимок с Docker-эталона
  и пересобрать ответы.
