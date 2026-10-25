# Nextcloud-заглушка (статическая имитация)

Статический сайт на nginx, который ведёт себя как настоящий Nextcloud для
внешнего наблюдателя (сканеры, боты, автоматические проверки), но не является
Nextcloud и ничего не хранит. Любая попытка входа заканчивается сообщением
«Неверное имя пользователя или пароль». PHP, база данных и реальная
аутентификация отсутствуют.

Поведение снято со снимка эталонного Nextcloud **32.0.14** (страница входа,
служебные эндпойнты, заголовки, cookie, коды ответов).

## Что имитируется

- **Страница входа** `/login` — реальная вёрстка Nextcloud с рабочей Vue-формой
  (логотип, поля, «Запомнить меня», «Войти с устройства», «Забыли пароль?»),
  фон, темизация, локализация en/ru по `Accept-Language`.
- **Неудачный вход**: POST `/login` → 303 на `/login?direct=1`, экран с
  подсвеченным полем и ошибкой «Неверное имя пользователя или пароль»,
  заголовок `X-Nextcloud-Bruteforce-Throttled`.
- **Сброс пароля**: POST `/lostpassword/email` → 200 `{"status":"success"}`,
  зелёное сообщение «если аккаунт существует, письмо отправлено» (как у оригинала).
- **Служебные эндпойнты**, по которым распознают Nextcloud:
  - `GET /status.php` → JSON с версией, `Access-Control-Allow-Origin: *`
  - `GET /ocs/v{1,2}.php/cloud/capabilities` → 412 без заголовка `OCS-APIRequest`,
    200 (xml или json) с ним
  - `GET /ocs/v{1,2}.php/cloud/user` → 401 (statuscode 997)
  - `/remote.php/dav`, `/remote.php/webdav`, `/public.php` → 401 +
    `WWW-Authenticate: Basic realm="Nextcloud"` + sabre-XML
  - `/.well-known/caldav|carddav` → 301 на `/remote.php/dav/`
  - `/.well-known/webfinger|nodeinfo|host-meta` → 404 + `X-NEXTCLOUD-WELL-KNOWN`
  - `/ocs-provider/`, `/ocm-provider/` (+ `X-NEXTCLOUD-OCM-PROVIDERS`)
  - `/index.php/204`, `/heartbeat`, `/cron.php`, `/csrftoken`, `/robots.txt`
  - маршруты `/apps/*`, `/settings/*` → 401 `{"message":"Current user is not logged in"}`
  - всё остальное → фирменная страница **404** Nextcloud
- **Заголовки и cookie** как у оригинала: CSP с `nonce`, генерируемым на каждый
  запрос, `X-Powered-By: PHP/8.3.33`, `X-Content-Type-Options`, `X-Frame-Options`,
  `Referrer-Policy`, сессионная cookie `ocXXXX`, `oc_sessionPassphrase`,
  `__Host-nc_sameSiteCookie{lax,strict}`.

Ресурсы, обращённые к реальному эталону, обезврежены: имя хоста заменяется на ваш
домен при установке, федеративный публичный ключ в `ocm-provider` заменён
плейсхолдером.

## Структура

```
nextcloud-stub/
  nginx/
    nextcloud-stub.conf          # server-блок (плейсхолдеры подставляет install.sh)
    snippets/
      ncstub_hdr_common.conf     # общие заголовки (на все ответы, вкл. статику)
      ncstub_hdr_php.conf        # заголовки и cookie «динамических» ответов
  www/                           # статика + внутренние шаблоны/тела
    core/ dist/ apps/ ...        # css, js, шрифты, изображения Nextcloud
    _tpl/                        # HTML-шаблоны входа (en/ru, обычный/ошибка)
    _svc/                        # тела служебных ответов (status, capabilities, ...)
  scripts/
    install.sh                   # установка на сервер
    update_version.py            # автообновление версии (для cron)
  VERSION                        # текущая имитируемая версия
  README.md
```

## Установка

На сервере (Debian/Ubuntu с nginx), от root, из каталога `nextcloud-stub`:

```bash
sudo DOMAIN=cloud.example.com \
     SSL_CERT=/etc/letsencrypt/live/cloud.example.com/fullchain.pem \
     SSL_KEY=/etc/letsencrypt/live/cloud.example.com/privkey.pem \
     bash scripts/install.sh
```

Скрипт:
1. спрашивает, включать ли автообновление версии (`WITH_AUTOUPDATE=yes|no` — без вопроса);
2. проверяет зависимости (nginx, утилиты; для автообновления — python3 и cron) и предлагает
   поставить недостающее через apt;
3. проверяет конфликт по домену/порту через `nginx -T` — чужой server-блок с тем же
   `server_name` на том же порту (чужие конфиги не трогает; обход — `FORCE=1`);
4. копирует статику в `/var/www/nc-stub/www` (меняется `INSTALL_DIR`);
5. подставляет домен в текстовые файлы;
6. ставит сниппеты в `/etc/nginx/snippets/` и конфиг в `sites-available`
   (или `conf.d`, если каталога нет), включает сайт;
7. генерирует случайное имя сессионной cookie;
8. `nginx -t` и перезагрузка;
9. если автообновление включено — копирует `update_version.py` и `VERSION` в постоянный
   каталог над статикой и ставит cron (`/etc/cron.d/nc-stub-version`);
10. в конце спрашивает, поставить ли coturn (см. раздел ниже).

Переменные (полный список — `bash scripts/install.sh --help`):

| Переменная | Назначение |
|---|---|
| `DOMAIN` | имя сайта (`server_name`), обязательно |
| `SSL_CERT`, `SSL_KEY` | сертификат и ключ (не нужны при `HTTP_ONLY=1`) |
| `LISTEN_ADDR` | адрес прослушивания, напр. `127.0.0.1` (за фронт-прокси); пусто — все интерфейсы |
| `PORT` | порт; по умолчанию 443 (TLS) или 80 (`HTTP_ONLY`). `HTTP_PORT` — старый алиас |
| `HTTP_ONLY=1` | plain HTTP без TLS (для локальных проверок) |
| `INSTALL_DIR` | куда положить статику (по умолчанию `/var/www/nc-stub/www`) |
| `ACCEPT_INSTALL_UTIL=yes` | ставить недостающие пакеты без вопроса (без ключа — вопрос `[y/N]`, без терминала — стоп) |
| `WITH_AUTOUPDATE=yes` | включить автообновление версии (cron + python3) без вопроса; `=no` — не включать |
| `MAJOR_POLICY` | `same` (по умолчанию) или `latest` — политика автообновления, см. ниже |
| `CRON_SCHEDULE` | расписание cron (по умолчанию `17 4 * * 1` — раз в неделю) |
| `WITH_COTURN=yes` | поставить coturn без вопроса; `=no` — пропустить (см. раздел coturn) |
| `COTURN_LISTEN_IP` | IP для coturn (по умолчанию — IP основного интерфейса) |
| `WITH_ALL=yes` | всё дополнительное без вопросов: `ACCEPT_INSTALL_UTIL`, `WITH_AUTOUPDATE`, `WITH_COTURN` (явно заданный ключ важнее, напр. `WITH_ALL=yes WITH_COTURN=no`); `FORCE` не включает |
| `FORCE=1` | продолжить, несмотря на конфликт домена/порта |
| `DISABLE_DEFAULT_SITE=1` | отключить дефолтный сайт nginx |
| `RELOAD_CMD` | команда перезагрузки (по умолчанию `systemctl reload nginx`) |

Значения «да» принимаются в любом регистре: `1`, `y`, `yes`, `да`.

Проверка после установки:

```bash
curl -sI https://cloud.example.com/status.php
curl -s  https://cloud.example.com/status.php
```

## Автообновление версии

`scripts/update_version.py` узнаёт последнюю стабильную версию Nextcloud с GitHub
(`nextcloud/server`), читает точную 4-компонентную версию из `version.php` тега и,
если она новее, правит версию в `status.json`, `capabilities.{xml,json}` и в
шаблонах входа (инлайн-конфиг и base64-блоки `initial-state`). Зависимостей нет.

```bash
python3 scripts/update_version.py --check      # только показать
python3 scripts/update_version.py --dry-run    # показать, что изменится
python3 scripts/update_version.py              # применить к www/ рядом со скриптом
```

**Какие каталоги обновляются.** nginx отдаёт сайт не из `www/` рядом со скриптом, а из
копии, которую сделал install.sh (`INSTALL_DIR`, по умолчанию `/var/www/nc-stub/www`).
При включённом автообновлении install.sh кладёт `update_version.py` и `VERSION` в каталог
над статикой (`/var/www/nc-stub/scripts/`, `/var/www/nc-stub/VERSION`), поэтому каталог,
из которого запускалась установка (в т.ч. временный у `deploy.sh`), потом не нужен.
cron обновляет то, что отдаёт сайт:

```bash
python3 /var/www/nc-stub/scripts/update_version.py --www /var/www/nc-stub/www
```

Каталоги передаются через `--www`, можно несколько раз.

Текущая версия каждого каталога берётся из его `_svc/status.json`, поэтому разошедшиеся
по версии каталоги обновляются корректно. Без `--www` обновляется только `www/` рядом со
скриптом, как раньше.

Политика мажора: `--major-policy same` (по умолчанию, оставаться в текущей ветке)
или `latest` (переходить на новый мажор, но не на релиз `x.y.0` — ждём первый патч).
Для cron install.sh ставит запуск раз в неделю со случайной задержкой `--jitter`
(меняется через `CRON_SCHEDULE`, напр. раз в месяц `"17 4 1 * *"`).

## coturn (TURN для Nextcloud Talk)

По `WITH_COTURN=yes` (или ответу `y` в конце установки) дополнительно ставится coturn —
TURN/STUN-сервер, который у Nextcloud обычно стоит рядом для звонков Talk:

- слушает `3478` по UDP и TCP на IP основного интерфейса (определяется через `ip route`,
  без iproute2 — по `/proc`; не определился — все интерфейсы; задать вручную —
  `COTURN_LISTEN_IP`);
- TLS/DTLS-листенер не поднимается (5349 свободен);
- доступ только по общему секрету (`use-auth-secret`), секрет случайный и нигде не
  публикуется; релей во внутренние сети запрещён (`denied-peer-ip`);
- диапазон релей-портов узкий и в фаерволе не открывается; при наличии ufw добавляются
  только правила `3478/udp` и `3478/tcp`;
- `/etc/turnserver.conf` пишется до установки пакета и сохраняется при ней — служба ни разу
  не стартует со штатным конфигом; после запуска скрипт проверяет, что служба поднялась.

## Ограничения

- Глубокую проверку WebDAV с реальной авторизацией пройти нельзя: заглушка всегда
  отвечает 401. Пассивные и активные сканеры до этого не доходят — они смотрят
  статус, capabilities, заголовки и страницу входа.
- Cache-buster статики (`?v=25944b14`) и хэш темизации (`e6c86420`) фиксированы по
  снимку и версией не управляются (версию не выдают).
- Нет живой сессии. Введённый логин при неудачном входе не подставляется обратно
  (редирект на `/login?direct=1`, поле пустое) — сознательно, чтобы не показывать
  подозрительный константный логин. Значения `session`-cookie, `oc_sessionPassphrase`
  и `X-Request-Id` выводятся из `$request_id`/счётчиков nginx и связаны между собой;
  реальную независимую случайность и эхо логина дал бы модуль njs (не подключён,
  чтобы не плодить зависимости на слабом сервере).
- Набор `capabilities` соответствует снимку эталона; он может быть уже, чем у
  Nextcloud с полным набором приложений.

## Тестирование локально

Проще всего — по обычному HTTP, без сертификата (`HTTP_ONLY=1`):

```bash
docker run -d --name nctest -p 8080:80 -v "$PWD:/src:ro" nginx:stable
# у образа свой дефолтный сайт на :80 — убираем, чтобы не перехватывал
docker exec nctest rm -f /etc/nginx/conf.d/default.conf
docker exec -e DOMAIN=localhost -e HTTP_ONLY=1 -e PORT=80 \
  -e RELOAD_CMD='nginx -s reload' -e ACCEPT_INSTALL_UTIL=yes \
  nctest bash /src/scripts/install.sh
curl -s http://localhost:8080/status.php
# открыть в браузере: http://localhost:8080/
```

С TLS (самоподписанный сертификат) — так же, но с `-p 8443:443`, `SSL_CERT`/`SSL_KEY`
вместо `HTTP_ONLY`.

Про дефолтный сайт nginx: на доменной TLS-раскатке он не мешает — наш `server_name`
перекрывает `default_server` для запросов к домену. Отключать его нужно, только если
хочешь, чтобы заглушка отвечала и на «голый» IP или чужой Host; тогда запусти
установку с `DISABLE_DEFAULT_SITE=1`. В локальном docker-тесте дефолт убираем вручную,
потому что там оба сервера слушают один порт с одинаковым `server_name`.
