# service-stubs

Статические заглушки (decoy-страницы), имитирующие популярные self-hosted сервисы.

Каждая заглушка — это сайт на **nginx без бэкенда**: ни базы данных, ни PHP/приложения,
ни реальной аутентификации — только статические файлы и директивы nginx. Для внешнего
наблюдателя (сканеры, боты, автоматические проверки) она выглядит как настоящий сервис:
та же страница входа, те же служебные эндпоинты, заголовки, cookie и коды ответов. При
этом заглушка ничего не хранит и не обрабатывает — любая попытка входа заканчивается
штатным ответом «неверные данные», а введённые данные нигде не читаются и не сохраняются.

Поведение каждой заглушки снято со снимка соответствующего сервиса конкретной версии и
воспроизводит его так, чтобы совпадали ответы на типовые проверки (детект-эндпоинты,
страница входа, заголовки), вплоть до побайтовой отдачи фронтенда и favicon.

## Сервисы

| Каталог | Сервис | Версия снимка |
|---|---|---|
| [`immich-stub`](immich-stub/) | [Immich](https://immich.app) — self-hosted фото/видео | 3.2.4 |
| [`nextcloud-stub`](nextcloud-stub/) | [Nextcloud](https://nextcloud.com) — self-hosted облако/файлы | 32.0.14 |
| [`jellyfin-stub`](jellyfin-stub/) | [Jellyfin](https://jellyfin.org) — self-hosted медиа-сервер | 10.10.7 |
| [`home-assistant-stub`](home-assistant-stub/) | [Home Assistant](https://www.home-assistant.io) — платформа умного дома | 2026.9.4 |



## Установка

У каждого сервиса свой `README.md` и `scripts/install.sh`. Коротко (Debian/Ubuntu, от root,
из корня репозитория):

```bash
sudo DOMAIN=example.com \
     SSL_CERT=/etc/letsencrypt/live/example.com/fullchain.pem \
     SSL_KEY=/etc/letsencrypt/live/example.com/privkey.pem \
     bash <service>-stub/scripts/install.sh
```

Для локального теста без TLS — `HTTP_ONLY=1 PORT=8080`.

Скрипт проверит зависимости (nginx и утилиты; недостающее предложит поставить через apt),
проверит отсутствие конфликтов по домену и порту (чужие конфиги не трогает), разложит
статику, подставит домен и пути, включит сайт и выполнит `nginx -t` перед перезагрузкой.

Ключи, общие для всех заглушек:

| Ключ | Что делает |
|---|---|
| `ACCEPT_INSTALL_UTIL=yes` | ставить недостающие пакеты без вопроса |
| `WITH_ALL=yes` | всё дополнительное без вопросов (явно заданный ключ важнее); `FORCE` не включает |
| `FORCE=1` | продолжить, несмотря на конфликт домена/порта |

У `nextcloud-stub` есть ещё `WITH_AUTOUPDATE` (автообновление версии по cron) и
`WITH_COTURN` (TURN-сервер на 3478). Без ключей скрипт задаёт вопросы `[y/N]`; без
терминала отвечает «нет», а на установку недостающих пакетов — останавливается.
Подробности и все параметры — в `README.md` каталога сервиса и в `install.sh --help`.

## Структура заглушки

```
<service>-stub/
  nginx/
    <service>-stub.conf        # server-блок (плейсхолдеры подставляет install.sh)
    snippets/                  # заголовки, maps, вся маршрутизация
  www/                         # статика сервиса + внутренние тела служебных ответов
  scripts/install.sh           # установка на сервер
  VERSION                      # имитируемая версия
  README.md
```

## Раскатка на сервере (из релизов)

Каждая заглушка публикуется отдельным архивом `<service>-stub.tar.gz` в
[релизах](../../releases) (собираются автоматически из тега, см. ниже). На сервер нужна
одна заглушка, поэтому тянем только её — скриптом `deploy.sh`.

`deploy.sh` сам скачивает нужный архив, распаковывает и запускает `install.sh`:

```bash
# один раз скачать deploy.sh
curl -H "Authorization: Bearer <TOKEN>" -sSL \
  https://raw.githubusercontent.com/sjotik/service-stubs/main/deploy.sh -o deploy.sh

# раскатать заглушку одной командой (от root)
sudo TOKEN=<TOKEN> DOMAIN=cloud.example.ru \
     SSL_CERT=/etc/letsencrypt/live/cloud.example.ru/fullchain.pem \
     SSL_KEY=/etc/letsencrypt/live/cloud.example.ru/privkey.pem \
     bash deploy.sh immich
```

- `<service>`: `immich` | `jellyfin` | `nextcloud` | `home-assistant` (последний аргумент).
- `TOKEN` — fine-grained PAT с доступом `Contents: read` на этот (приватный) репозиторий.
- `REF` — какой релиз брать: `latest` (по умолчанию) или конкретный тег, напр.
  `REF=v2026.10.06`.
- Локальный тест без TLS: `... HTTP_ONLY=1 PORT=8080 bash deploy.sh immich`.
- Ключи `install.sh` (`ACCEPT_INSTALL_UTIL`, `WITH_ALL`, `FORCE`, у nextcloud — `WITH_AUTOUPDATE`,
  `WITH_COTURN`) передаются так же; без терминала (cron, CI) задай их явно, напр. `WITH_ALL=yes`.
- Обновление — повторить ту же команду (новый релиз подтянется; `install.sh` идемпотентен).

### За фронт-прокси (xray / 3x-ui, несколько заглушек на одном сервере)

Если на `:443` стоит xray/3x-ui c **SNI-passthrough** (TLS не терминируется прокси, а
пробрасывается до бэкенда), каждая заглушка терминирует TLS **своим сертификатом** и слушает
на своём loopback-порту. Указываешь `SSL_CERT`/`SSL_KEY` (как обычно) + `LISTEN_ADDR=127.0.0.1`
+ `PORT`. Заглушки на разных портах → **не конфликтуют** за 80/443:

```bash
sudo TOKEN=<TOKEN> DOMAIN=photos.example.com \
     SSL_CERT=/etc/letsencrypt/live/photos.example.com/fullchain.pem \
     SSL_KEY=/etc/letsencrypt/live/photos.example.com/privkey.pem \
     LISTEN_ADDR=127.0.0.1 PORT=8443 \
     bash deploy.sh immich
# -> nginx заглушки: listen 127.0.0.1:8443 ssl;  (свой серт, наружу не торчит, без 80-редиректа)
# в xray пробрасывай на 127.0.0.1:8443 по нужному SNI.
```

- `LISTEN_ADDR=127.0.0.1` — слушать только loopback (порт наружу не открыт). Не задан — все интерфейсы.
- `PORT` — свой порт у каждой заглушки (immich→8443, jellyfin→8444, nextcloud→8445,
  home-assistant→8446), чтобы не перекрывали друг друга. (`HTTP_PORT` — старый алиас, только для `HTTP_ONLY`.)
- `SSL_CERT`/`SSL_KEY` — сертификат этой заглушки (TLS терминирует сама заглушка).
- `DOMAIN` — домен (идёт в `server_name`, а у nextcloud — ещё и в тела ответов).
- 80-редирект и прослушивание 443 на всех интерфейсах создаются **только** в standalone
  (без `LISTEN_ADDR`/`PORT`). За прокси они не нужны — не создаются.
- Если TLS всё же держит прокси и заглушке серт не нужен — `HTTP_ONLY=1 LISTEN_ADDR=127.0.0.1 PORT=8443` (plain HTTP на loopback).

## Релизы и сборка архивов (CI)

Архивы собираются GitHub Actions (`.github/workflows/release.yml`) на **пуш тега** `v*`:

```bash
git tag v2026.10.06
git push origin v2026.10.06
```

Workflow пакует каждую `*-stub/` в `*-stub.tar.gz` и создаёт релиз с этими архивами.
Так у каждого релиза — своя версия снимков; `deploy.sh` по умолчанию берёт `latest`.
