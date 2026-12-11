# UniFi: бэкап и обновление на Ubuntu Server

**Сценарий:** контроллер UniFi Network на Ubuntu Server → бэкап → обновление контроллера → последовательное обновление точек доступа (AP) по одной.

![Схема порядка обновления: бэкап → контроллер → точки по одной](../../assets/network/unifi/update-flow.svg)

## Оглавление

- [0. Ограничения для РФ — прочитать первым](#0-ограничения-для-рф--прочитать-первым)
- [1. Подготовка (чек-лист)](#1-подготовка-чек-лист)
- [2. Бэкап контроллера](#2-бэкап-контроллера)
- [3. Обновление контроллера на Ubuntu](#3-обновление-контроллера-на-ubuntu)
- [4. Последовательное обновление точек доступа](#4-последовательное-обновление-точек-доступа)
- [5. Проверка и откат](#5-проверка-и-откат)
- [6. Частые ошибки](#6-частые-ошибки)
- [7. Переход на 10.6.109 и жизнь после standalone](#7-переход-на-106109-и-жизнь-после-standalone)

---

## 0. Ограничения для РФ — прочитать первым

> **Коротко:** «кирпичей» нет, локальный контроллер и точки работают. Серверы Ubiquiti блокируют российские IP (`www.ui.com`, `fw-download.ubnt.com`, а у части провайдеров и `dl.ui.com` отвечает `451`), но **архив Glenn R. на `api.glennr.nl` (Нидерланды), `repo.mongodb.org` и GitHub из РФ открываются** — поэтому контроллер можно обновить **без VPN**. Автообновление точек кнопкой в Web UI при этом всё равно не работает: оно ходит на заблокированный `fw-download.ubnt.com` (раздел 4).

| Что | Статус в РФ | Что делать |
|---|---|---|
| Локальный контроллер на Ubuntu + принятые AP | ✅ Работают как обычно | Можно обновлять |
| **`dl.ui.com`** — CDN с `.deb` и прошивками | ⚠️ Зависит от провайдера: у части открывается, у других — `HTTP/2 451 Unavailable For Legal Reasons` (гео-блок по закону, проверено 16.11.2026) | Проверить первой командой из «Проверка за 30 секунд». При `451` основной источник без VPN — **архив Glenn R.** на `api.glennr.nl` (раздел 3) |
| Файлы прошивок `fw-download.ubnt.com` (и старый `fw-update.ubnt.com`) | ❌ `403 Forbidden` с RU IP | Качать `.bin` зеркалом через GitHub Actions (раздел 4.1) либо через VPN/зарубежный хост |
| API метаданных `fw-update.ui.com/api/firmware-latest` | ⚠️ Отвечал из-за рубежа (проверено 16.11.2026); из РФ не проверяли — именно на нём работают раннеры GitHub | Справочник версий/sha256 по кодам платформ; себе проверить: `curl -s "https://fw-update.ui.com/api/firmware-latest?filter=eq~~platform~~U7LR&filter=eq~~channel~~release" \| head -c 300` |
| APT-репозиторий `www.ui.com/downloads/unifi/debian` | ❌ `403` с RU IP **и** фактически мёртв для всех: Ubiquiti перестала публиковать там пакеты после 10.0.x, индекс `Packages` пустой | `apt install unifi` больше не рабочий путь. Только прямой `.deb` (раздел 3, Способ 2) |
| `api.glennr.nl` — архив Glenn R. (Нидерланды) | ⚠️ Проверить у себя: `curl -s "https://api.glennr.nl/api/network-latest?version=latest"` | Запасной источник `.deb` без VPN (раздел 3, Способ 2) |
| `repo.mongodb.org` | ✅ Доступен, для `focal` есть 4.4/5.0/6.0/7.0/8.0 | Обновление MongoDB без VPN |
| `github.com`, `raw.githubusercontent.com`, ассеты релизов (`objects.githubusercontent.com`) | ✅ Доступны и быстрые — проверено дважды на реальном сервере: `.deb` контроллера 149 МБ (≈4,6 МБ/с) и `.bin` прошивок точек | Зеркала скриптов (раздел 3, Способ 3), релиз-зеркала `.deb` и прошивок (разделы 3 и 4.1) |
| Облачный доступ `unifi.ui.com` / SSO-вход | ❌ Блокировки/отключения с RU IP | **Обязательно:** локальный Super Admin + SSH-пароли до обновления! |

**Критично до любых действий:**

1. Создайте/проверьте **локального администратора**: `Settings → Admins & Users` (не только UI.com SSO).
2. Запишите SSH-доступ к точкам: `Settings → System → Advanced → Device Authentication`.
3. Отключите автообновления прошивок, чтобы все AP не перезагрузились разом: `Settings → System → Updates` → выключить.

> Про регион Wi-Fi: при выборе страны `Russia` недоступны 6 ГГц (Wi-Fi 6E/7) и часть каналов 5 ГГц по регуляторной таблице. Обычные 2.4/5 ГГц работают.

---

## 1. Подготовка (чек-лист)

- [ ] Локальный Super Admin создан, вход проверен.
- [ ] SSH-пароль устройств записан.
- [ ] Автообновления AP выключены.
- [ ] Есть доступ к Ubuntu по SSH.
- [ ] Проверена доступность хостов (раздел 3, «Проверка за 30 секунд»): `dl.ui.com`, `repo.mongodb.org`, `api.glennr.nl`.
- [ ] Подготовлен VPN/прокси (например, Outline) — нужен в основном для прошивок AP и если `dl.ui.com` у вас всё же закрыт.
- [ ] Записаны текущие версии: контроллер (`Settings → System → About`) и AP (`Devices`).

### Диагностика: узнайте свои версии и пути (5 минут)

```bash
lsb_release -a
dpkg -l | grep -E 'unifi|mongodb'
systemctl cat unifi | grep -i dbpath
```

Что смотреть:

- **Версия UniFi** — из `dpkg -l` (например, `7.2.97`).
- **Путь к данным** — из `dbpath`:
  - `/usr/lib/unifi/data/db` → UniFi **7.x**, бэкапы в `/usr/lib/unifi/data/backup/`
  - `/var/lib/unifi/data/db` → UniFi **8.x+**, бэкапы в `/var/lib/unifi/data/backup/`
- **Ubuntu 20.04 (focal)** — стандартная поддержка закончилась в мае 2025. Потолок версий UniFi на ней такой (проверено по коду скрипта Glenn R. и по репозиториям Ubuntu/MongoDB):

| Версия UniFi | Java | MongoDB | Ставить на Ubuntu 20.04? |
|---|---|---|---|
| 7.5.187 (последняя 7.x) | 17 | ≤ 4.4 | ✅ промежуточный шаг |
| 8.4.62 / **8.5.6** (последняя 8.x, 09.10.2024) | 17 | ≤ 7.0 | ✅ **оптимум для focal** |
| 9.0.118 (18.03.2026) | 17 или 21 | ≤ 8.0 | ⚠️ технически можно (`openjdk-21` и `mongodb-org 8.0` в focal есть), но официально Ubiquiti для 9.x+ требует Debian 12 / Ubuntu 22.04+ |
| 10.1+ (актуальная **10.6.109**, 23.10.2026) | **25** | 3.6–8.0 | ✅ проверено: `openjdk-25` в focal нет, но ставится `temurin-25-jre` (Adoptium `packages.adoptium.net` для focal либо репозиторий Glenn R.). Официально Ubiquiti для legacy Network Server поддерживает Ubuntu 22.04+ — см. разделы 7.3 и 7.5 |

- **AVX у процессора** — обязателен для официального MongoDB новее 4.4. Проверьте: `grep -o -m1 avx /proc/cpuinfo`. Пусто → либо остаётесь на MongoDB 4.4 (потолок UniFi 8.0.x), либо берёте `mongod`, скомпилированный Glenn R. под CPU без AVX: компоненты `mongod/5.0`…`mongod/8.0` в том же репозитории `apt.glennr.nl/repo focal`, его скрипт предлагает это сам.

> Дальнейший рост после 10.6.x возможен только через **UniFi OS Server** на Ubuntu 24.04+ (legacy Network Application закончилось на 10.6): ставится новая система, восстанавливается ваш `.unf`-бэкап. Подробности и два маршрута — раздел 7.

> ⚠️ **Не вставляйте в терминал строки с комментариями** (`# ...`, особенно на русском). В `zsh` это ломает команды: `apt` начнёт искать пакеты с именами `#`, `если`, `попросит` и т.д. Комментарии — только в мануал, не в консоль.

---

## 2. Бэкап контроллера

Выполните **минимум способ А**. Лучше — А + Б.

### Способ А — через Web UI (быстро)

1. Откройте контроллер: `https://<IP>:8443` (или `:443`).
2. `Settings → System → Backups`.

![Экран Backups: Restore / Download, Auto Backup](../../assets/network/unifi/01-backup-settings.png)

3. Нажмите **Download** → выберите **Settings Only** (или полный бэкап) → скачайте файл `.unf`.

![Диалог Download Backup: Settings Only](../../assets/network/unifi/02-backup-download-dialog.png)

4. Сохраните `.unf` на внешнее хранилище. Проверьте размер (обычно 10–50 МБ).

> Включите **Auto Backup** (Weekly) — бэкапы хранятся локально на сервере, не в UI Account.

### Способ Б — файлы на сервере (надёжно)

Сначала определите путь к данным (см. диагностику в разделе 1). Дальше — под ваш путь:

```bash
# UniFi 7.x (путь /usr/lib/unifi/data)
sudo mkdir -p /root/unifi-backup-$(date +%F)
sudo cp -a /usr/lib/unifi/data/backup/ /root/unifi-backup-$(date +%F)/
sudo cp -a /usr/lib/unifi/data/keystore /root/unifi-backup-$(date +%F)/ 2>/dev/null
sudo cp -a /usr/lib/unifi/data/system.properties /root/unifi-backup-$(date +%F)/ 2>/dev/null

# UniFi 8.x+ (путь /var/lib/unifi/data) — те же команды, замените /usr/lib на /var/lib
```

> Ошибка `No such file or directory` на `/var/lib/unifi/data/backup/` означает, что у вас UniFi 7.x — используйте `/usr/lib/unifi/data/backup/`.

### Способ В — дамп MongoDB (полный клон)

> **Важно:** `mongodump` работает с **запущенным** MongoDB. Не останавливайте `unifi` перед дампом — иначе `mongod` тоже встанет и дамп упадёт. MongoDB контроллера слушает порт **27117**, а не 27017.

```bash
which mongodump
mongodump --port 27117 --db unifi --out /root/unifi-mongo-$(date +%F)
```

> Если контроллер в VM — перед обновлением сделайте снапшот VM. Это самый быстрый откат.

---

## 3. Обновление контроллера на Ubuntu

> Порядок важен: **сначала контроллер, потом точки.** Точки не обновляйте до контроллера.

### Проверка за 30 секунд: что у вас доступно без VPN

```bash
curl -sI https://dl.ui.com/unifi/8.5.6/unifi_sysvinit_all.deb | head -1
curl -sI https://repo.mongodb.org/apt/ubuntu/dists/focal/mongodb-org/7.0/Release | head -1
curl -s "https://api.glennr.nl/api/network-latest?version=latest"
curl -sI https://fw-download.ubnt.com/ | head -1
```

Что должно быть: `HTTP/2 200` (или `301`/`302`) на `repo.mongodb.org`, JSON вида `{"latest_release":"10.6.109"}` на `api.glennr.nl`, `avx` в выводе последней команды. На `fw-download.ubnt.com` из РФ ожидаемо `403` — это нормально и **не мешает**: скрипт Glenn R. пробует этот хост только третьим по счёту (см. Способ 3).

Про `dl.ui.com` возможны два исхода:

- `HTTP/2 200` — **VPN не нужен вообще**: скрипт скачает `.deb` первым же источником из своего списка.
- `HTTP/2 451` (Unavailable For Legal Reasons) — гео-блок по «юридическим причинам», встречается у части российских провайдеров. Тогда рабочий источник без VPN — **архив Glenn R.**: проверьте его так же и подставьте ссылку скрипту через `--custom-url` (раздел 3, Способ 3, п. 3):

```bash
curl -sIL "https://api.glennr.nl/api/download/network/8.5.6/r/ac46-debian-8.5.6-6fddd742-ccbb-46ec-a892-2b8baeedf643.deb" | grep -Ei '^HTTP/|content-length|location' | head -6
```

`HTTP/2 200` и `content-length` порядка 150–200 млн байт — архив отдаёт файл, можно обновляться без VPN.

### Способ 1 — APT (в 2026 не работает, только для справки)

```bash
sudo apt update
sudo apt install --only-upgrade unifi
sudo systemctl status unifi
```

❌ Путь через `apt` закрыт по двум причинам сразу: репозиторий `www.ui.com/downloads/unifi/debian` отдаёт `403` российским IP **и** Ubiquiti перестала публиковать в нём пакеты после 10.0.x (индекс `Packages` пустой). Официальный способ теперь — прямой `.deb`. Используйте Способ 2 или 3.

### Способ 2 — вручную `.deb` (без VPN)

> **Самый быстрый путь в РФ (проверено 2026-11-16): готовый релиз в этом репозитории.** Серверу не нужно качать ничего с серверов Ubiquiti: пакет уже скачан раннером GitHub Actions (IP вне РФ), sha256 сверен с официальным и прикреплён к релизу: `unifi_8.5.6.deb`, 149 444 098 байт.
>
> **Если репозиторий публичный** — сервер тянет ассет сам, без VPN и без рабочей станции:
>
> ```bash
> cd ~
> curl -fL -o unifi_8.5.6.deb https://github.com/m0xvi/manualISASIS/releases/download/unifi-8.5.6/unifi_8.5.6.deb
> sha256sum unifi_8.5.6.deb
> sudo bash unifi-update.sh --custom-url "file://$(pwd)/unifi_8.5.6.deb"
> ```
>
> Флаг `-L` обязателен: `github.com` отдаёт `302` на `objects.githubusercontent.com` (тот же CDN, что `raw.githubusercontent.com`, из РФ работает). Ожидаемые значения: размер `149444098`, sha256 `6690a813c38f6f715c2b37fb36eadff6afa0d81a5b8d9729d4bbd63ac57fb690`.
>
> **Если репозиторий приватный** — ассет требует авторизации, забираем через рабочую станцию:
>
> 1. На рабочей станции (браузер с вашим логином GitHub): `https://github.com/m0xvi/manualISASIS/releases/tag/unifi-8.5.6` → скачать `unifi_8.5.6.deb`. Либо, если установлен `gh`: `gh release download unifi-8.5.6 --repo m0xvi/manualISASIS`.
> 2. Передать на сервер: `scp unifi_8.5.6.deb <user>@<IP-сервера>:~/`
> 3. На сервере проверить и скормить скрипту напрямую (curl внутри скрипта умеет читать `file://`):
>    ```bash
>    sha256sum ~/unifi_8.5.6.deb
>    sudo bash unifi-update.sh --custom-url file:///home/<user>/unifi_8.5.6.deb
>    ```
>    Версию скрипт возьмёт из содержимого пакета (`dpkg -I`), а не из имени файла; важно лишь передать точный путь и чтобы в аргументе было «.deb» — иначе опция `--custom-url` отклонит ссылку.
> 4. В главном меню скрипта — `1`, на вопрос `Did you confirm that this upgrade is supported? (y/N)` — `y`, дальше по таблице вопросов из Способа 3.
>
> Почему не `git pull`: GitHub не принимает файлы больше 100 МБ в дерево репозитория, поэтому зеркало живёт в **релизе** (прикрепление к репозиторию), а не в коммитах. Чтобы зазеркалировать другую версию: в `.github/workflows/fetch-unifi-deb.yml` поменять `UNIFI_VERSION` и `EXPECTED_SHA256` (сумму взять из `https://api.glennr.nl/api/network-release?version=<версия>`) и запушить — раннер скачает, проверит и создаст новый релиз сам.
>
> ⚠️ **Репозиторий публичный = релиз с пакетом Ubiquiti общедоступен** (редистрибуция проприетарного пакета — осознанное решение владельца). После обновления наведите порядок: `gh release delete unifi-8.5.6 --repo m0xvi/manualISASIS --yes` и/или вернуть репозиторию приватность. И следите, чтобы в коммиты не попадали логи, бэкапы и конфиги с реальными IP, именами устройств и паролями: мануал намеренно использует плейсхолдеры, скриншоты проверены на отсутствие таких данных (аудит 2026-11-16).

**1. Скачайте `.deb` нужной версии** — шаблон URL: `https://dl.ui.com/unifi/<версия>/unifi_sysvinit_all.deb`

```bash
curl -o ~/unifi_8.5.6.deb https://dl.ui.com/unifi/8.5.6/unifi_sysvinit_all.deb
```

Файл большой (~150 МБ) — после скачивания обязательно проверьте его:

```bash
dpkg-deb -f ~/unifi_8.5.6.deb Package Version
sha256sum ~/unifi_8.5.6.deb
```

`dpkg-deb -f` должен напечатать `unifi` и `8.5.6`. Контрольные суммы (с официального API Glenn R.):

| Версия | sha256 |
|---|---|
| 8.5.6 | `6690a813c38f6f715c2b37fb36eadff6afa0d81a5b8d9729d4bbd63ac57fb690` |
| 9.0.118 | `63bc502dcaa64ab06d588c777f6f5464c69b0319597801a85cdf397d976bf81b` |

**2. Если `dl.ui.com` у вас всё же закрыт** — возьмите тот же файл из архива Glenn R. (сервер в Нидерландах). API отдаёт готовую ссылку и контрольные суммы:

```bash
curl -s "https://api.glennr.nl/api/network-release?version=8.5.6&server=archive"
curl -o ~/unifi_8.5.6.deb "https://api.glennr.nl/api/download/network/8.5.6/r/ac46-debian-8.5.6-6fddd742-ccbb-46ec-a892-2b8baeedf643.deb"
```

**3. Третий вариант — скачать на зарубежном хосте и передать по `scp`** (VPN-клиент на сервере UniFi не нужен, маршруты не меняются). Так как сервер Outline у вас стоит за границей, проще всего скачать на нём:

```bash
ssh <user>@<outline-сервер> "curl -o /tmp/unifi.deb https://dl.ui.com/unifi/8.5.6/unifi_sysvinit_all.deb"
scp <user>@<outline-сервер>:/tmp/unifi.deb ~/unifi_8.5.6.deb
```

**4. Подготовьте зависимости до установки.** Без этого UniFi 8.x не стартует:

```bash
sudo apt update
sudo apt install -y openjdk-17-jre-headless
```

> ⚠️ **MongoDB нельзя перепрыгнуть:** с 4.4 на 7.0 идут только последовательно — 4.4 → 5.0 → 6.0 → 7.0, и на каждом шаге нужно поднимать `featureCompatibilityVersion`. Вручную это долго и легко сломать базу. Поэтому для перехода MongoDB используйте скрипт Glenn R. (Способ 3) — он делает всю цепочку сам, а `--custom-url` позволяет подсунуть ему уже скачанный вами `.deb`.

**5. Установите** (если MongoDB и Java уже в порядке, например вы идёте на 7.5.187):

```bash
sudo dpkg -i ~/unifi_8.5.6.deb
sudo apt -f install
sudo systemctl restart unifi
```

> Ошибка `dpkg: cannot access archive 'unifi_sysvinit_all.deb'` означает, что файла с таким именем нет. Смотрите `ls ~/` — файл лежит под другим именем (например, `e1f2-debian-7.2.97-c3d73be1d6e14b35ae804ac666ceeade.deb`), и ставить его нужно по реальному имени или через `~/e1f2-*.deb`.

### Способ 3 — Glenn R. Easy Update Script (рекомендуемый)

Скрипт сам проходит всю цепочку: Java, последовательное обновление MongoDB, скачивание `.deb`, перезапуск контроллера.

**1. Скачать.** Не `curl https://glennr.nl/s/unifi-easy-update | bash` — это веб-страница (HTML), а не скрипт (`bash: line 1: !DOCTYPE`). Правильно:

```bash
curl -sO https://get.glennr.nl/unifi/update/unifi-update.sh
bash -n unifi-update.sh && echo SYNTAX_OK
```

> **Проверяйте файл перед запуском!** Ошибка `line 391: syntax error: unexpected end of file` означает, что файл скачался **оборванным** (соединение режется на середине). Не запускайте такой файл — удалите и скачайте заново. `bash -n` проверяет синтаксис без запуска: нет `SYNTAX_OK` — файл битый. Целый файл — это ~11 800 строк и первая строка `#!/bin/bash` (`wc -l unifi-update.sh`, `head -1 unifi-update.sh`).

Если `get.glennr.nl` режет загрузку (в РФ бывает стабильно на одной и той же строке) — зеркало на GitHub, оно качается целиком:

```bash
curl -sO https://raw.githubusercontent.com/Primitiv0/unifi-installer-updater/main/unifi-update.sh
bash -n unifi-update.sh && echo SYNTAX_OK
```

**2. Обезвредить самообновление скрипта (важно для зеркала!).** Зеркало на GitHub содержит скрипт версии **9.2.6**, а актуальная — **9.9.9**. При запуске скрипт сверяет версии, **удаляет сам себя** и заново качает себя с `get.glennr.nl` — то есть снова получает оборванный файл, а рабочая копия уже удалена. Проверить и обойти:

```bash
curl -s "https://api.glennr.nl/api/latest-script-version?script=unifi-update"
sed -n '5p' unifi-update.sh
sed -i '5s/9\.2\.6/9\.9\.9/' unifi-update.sh
sed -n '5p' unifi-update.sh
bash -n unifi-update.sh && echo SYNTAX_OK
```

Подмена номера версии в шапке (строка 5) отключает самообновление. Расплата: скрипт 9.2.6 ничего не знает про UniFi 10.x (Java 25, MongoDB 8.0) и в меню предлагает максимум **8.4.62** — для Ubuntu 20.04 это как раз нужный потолок.

**3. Запустить** (обязательно от root):

```bash
sudo bash unifi-update.sh
```

Скрипт спросит стадию релиза (выбирайте `Stable`) и покажет меню версий — для 7.2.97 это 7.3.83, 7.4.162, 7.5.187, 8.0.28 … 8.4.62. Отвечайте по ходу, команды с комментариями `#` не вставляйте.

Рекомендуемая лестница для Ubuntu 20.04 (два запуска, после каждого — проверка Web UI):

```bash
sudo bash unifi-update.sh
sudo bash unifi-update.sh --custom-url "https://api.glennr.nl/api/download/network/8.5.6/r/ac46-debian-8.5.6-6fddd742-ccbb-46ec-a892-2b8baeedf643.deb"
```

первый запуск → в меню `7.5.187`, второй → последняя 8.x из архива Glenn R. Если у вас `dl.ui.com` отвечает `200`, вторую команду можно упростить до `--custom-url https://dl.ui.com/unifi/8.5.6/unifi_sysvinit_all.deb`; при `451` оставляйте архивную ссылку. Ключ `--custom-url` жёстко фиксирует версию и источник файла — меню версий при этом не показывается, а скачанный файл скрипт проверяет сам (пакет `unifi`, версия как в ссылке).

**4. Почему VPN обычно не нужен.** Скрипт перебирает источники `.deb` в таком порядке:

1. `https://dl.ui.com/unifi/<версия>/unifi_sysvinit_all.deb` ← пробуется **первым**
2. `https://dl.ui.com/unifi/<версия-release>/unifi_sysvinit_all.deb`
3. `https://fw-download.ubnt.com/...` ← из РФ `403`, но к этому шагу дело обычно не доходит
4. `https://api.glennr.nl/api/download/network/...` ← архив Glenn R. (Нидерланды)

Заблокированный Ubiquiti-хост — только третий в списке, поэтому при живом `dl.ui.com` обновление проходит без VPN. Если же провайдер отдаёт на `dl.ui.com` код `451` (гео-блок, проверено на реальной сети 16.11.2026), шаги 1–3 отпадают и скрипт доходит до архива — но надёжнее сразу указать архивную ссылку через `--custom-url` (п. 3 выше): скрипт скачает файл из Нидерландов и сам проверит, что это пакет `unifi` нужной версии.

**Вопросы скрипта и что отвечать** (после выбора пункта `1` в главном меню):

| Вопрос скрипта | Ответ |
|---|---|
| `Do you want to add "127.0.0.1 localhost" to your /etc/hosts file? (Y/n)` | `Enter` (Y) |
| `Do you allow the script to remove the broken packages? (Y/n)` | `Y` — у вас сломан репозиторий MongoDB 4.4 с истёкшим ключом |
| `Do you want to proceed with uninstalling the unsupported JAVA version(s)? (y/N)` | `y` — уберёт старые OpenJDK 8/11, поставит 17 |
| `Do you want to continue the script? (y/N)` | `y` |
| Шаги цепочки MongoDB `4.4 → 5.0 → 6.0 → 7.0` | `Y`/`Enter` на каждом |
| `The script will keep the latest 5 backup files, do you want to free up the disk space? (y/N)` | `N` — бэкапы не трогать |
| `Can we continue with the device upgrade? (Y/n)` | **`N`** — прошивки AP лежат на заблокированных хостах, точки обновляем вручную (раздел 4) |
| `Can we proceed with the firmware download/caching? (Y/n)` | **`N`** — то же самое |
| Всё про Cloud / email / 2FA / remote access | `N` — облако из РФ недоступно |
| `Would you like to provide another download link? (Y/n)` | Появится, если ссылка не скачалась: `Y` и вставить архивную ссылку (или `file:///...`, см. п. 5) |
| `Do you want to keep the script on your system after completion? (Y/n)` | `Y` или `Enter`. При `N` скрипт **удалит собственный файл** по завершении — и следующий запуск начнётся с `bash: unifi-update.sh: No such file or directory` |
| `Do you want to proceed with creating a backup? (Y/n)` | `Y` — скрипт сам снимет `.unf` в `…/data/backup/glennr-unifi-backups/` перед апгрейдом |
| `What is your UniFi Network Application Username?` / пароль | Локальный Super Admin (тот самый, из чек-листа); используется только для входа в API ради бэкапа, не сохраняется |
| `What would you like to do with the script login events?` | `3` (Skip) — меньше движений по базе; любой вариант на обновление не влияет |

Закладывайте 10–40 минут: цепочка MongoDB плюс скачивание ~150 МБ. Терминал не закрывать. Выйти из меню без изменений — пункт `7` (`Cancel Script`).

**5. Если `.deb` уже лежит на сервере** (скачан через зарубежный хост, Способ 2) и все внешние источники закрыты — скормите его скрипту напрямую через `file://`:

```bash
sudo bash unifi-update.sh --custom-url file:///home/<user>/unifi_8.5.6.deb
```

> `curl` внутри скрипта умеет читать `file://`, так что локальный HTTP-сервер не нужен (и не нужен осмысленный порт: любые цифры в URL могли бы помешать резервному разбору версии из ссылки). Версию скрипт берёт из содержимого пакета через `dpkg -I`; единственное требование к аргументу — наличие подстроки «.deb», иначе `--custom-url` отклонит ссылку. После «скачивания» скрипт сверит содержимое: пакет должен быть `unifi` той же версии — иначе попросит другую ссылку.

> ⚠️ Скрипт и `apt` работают на самом сервере: VPN, включённый только на рабочей станции, серверу не помогает. Если без VPN никак — ставьте клиент на сервер (Outline) либо качайте файл на зарубежном хосте и передавайте `scp` (Способ 2, п. 3).

> ⚠️ **MongoDB и версии:** UniFi 7.5–8.0 → MongoDB ≤ 4.4, 8.1+ → ≤ 7.0, 9.x → ≤ 8.0, 10.x → ≤ 8.0 + Java 25. Не прыгайте с 7.x сразу на 9.x/10.x: MongoDB не умеет скакать через мажорные версии, а для 10.x на Ubuntu 20.04 нет Java 25. Если после обновления контроллер не стартует — проверьте `mongosh --version` и `sudo journalctl -u unifi -f`.

### Docker (если контроллер в контейнере)

Docker Hub из РФ доступен без VPN, а образ уже содержит приложение — обращаться к `dl.ui.com` не нужно:

```bash
docker pull lscr.io/linuxserver/unifi-network-application:latest
docker compose up -d
```

Классический образ Ubiquiti-сообщества — `jacobalberty/unifi` (именно `alberty`, частая опечатка). Конфигурация переносится восстановлением `.unf`-бэкапа в свежий контейнер; внешний MongoDB нужен отдельным контейнером (`mongo:7.0`, версия пинится явно, не `latest`).

---

## 4. Последовательное обновление точек доступа

> **Правило:** обновляйте **по одной AP**. Дождитесь статуса `Connected` и стабильной работы Wi-Fi, затем берите следующую.
>
> **Обновлять точки не обязательно.** Контроллер 8.x управляет AP и на старых прошивках: обновление — это новые функции и гигиена, а не требование совместимости. Сначала проверьте, есть ли апдейт для ваших моделей вообще (4.1, шаг 2).
>
> **В РФ кнопка Update не работает даже после обновления контроллера:** прошивку качают контроллер и сама точка, с `fw-download.ubnt.com` / `fw-update.ui.com`, а они отдают RU IP `403`/`451`. Проверенный обход — зеркало `.bin` в релизе этого репозитория + Custom Upgrade с локального HTTP-сервера на контроллере (4.1).

### 4.1 Проверенный путь: зеркало `.bin` в релизе → локальный HTTP → Custom Upgrade

> **Проверено на практике (ноябрь 2026):** парк 29 AP (`U7LR`, `U7LT`, `BZ2`, `BZ2LR`) под контроллером UniFi 8.5.6 на Ubuntu 20.04, точки в трёх разных подсетях (L3-адопция); 12 точек, которым апдейт действительно был нужен, обновлены одна за другой через Custom Upgrade с локального HTTP-сервера на контроллере — без единой ошибки и без VPN. Выход точек в интернет для этого пути **не нужен**: файл они забирают у контроллера.

**Шаг 0. Выключить автообновления:** `Settings → System → Updates`. Иначе контроллер дёрнет все точки разом, упрётся в `403` и может перезагрузить их в неподходящий момент.

**Шаг 1. Узнать коды платформ и текущие версии своих устройств.** API Ubiquiti понимает только внутренний код (`U7LR`, `UAL6`, `USL16P`…), названия из Web UI (`UAP-AC-LR`, `U6-Lite`) в нём не ищутся, а фильтра по `model` нет вовсе (HTTP 400 `Column model is not allowed`). Код — это поле `model` устройства в базе контроллера:

```bash
mongo --port 27117 ace --eval 'db.device.find({}, {_id:0, name:1, model:1, version:1, ip:1}).forEach(function(d){print(d.ip + "  " + d.model + "  " + d.version + "  " + (d.name || "-"))})'
```

Пример вывода (строка на точку):

```text
10.0.20.11  U7LR   6.6.77.15402  ap-2floor-east
10.0.20.12  U7LT   6.6.77.15402  ap-lobby
10.0.30.21  BZ2LR  4.3.28.11361  ap-storage
10.0.30.22  BZ2LR  4.0.80.10875  ap-old-spare
```

На большом парке удобнее сгруппировать устройства по `model`+`version` — отстающие точки видны сразу:

```bash
mongo --port 27117 ace --eval 'db.device.aggregate([{$group:{_id:{model:"$model",version:"$version"},count:{$sum:1},ips:{$push:"$ip"}}},{$sort:{"_id.model":1,"_id.version":1}}]).forEach(function(g){print(g._id.model + "  " + g._id.version + "  x" + g.count + "  " + g.ips.join(", "))})'
```

```text
BZ2    4.3.28.11361  x5   10.0.30.21, 10.0.30.23, 10.0.30.24, 10.0.30.25, 10.0.30.26
BZ2LR  4.0.80.10875  x1   10.0.40.7          <- отстающая
BZ2LR  4.3.28.11361  x9   10.0.30.22, ...
U7LR   6.6.77.15402  x2   10.0.20.31, 10.0.20.32   <- отстающие
U7LR   6.8.2.15592   x5   10.0.20.11, ...
U7LT   6.8.2.15592   x4   10.0.20.12, ...
```

Каждую группу сверяете с последним release в справочнике кодов (шаг 2); группы, где версия совпадает, не трогаете.

Когда целевые версии известны, отстающие выбираются одним запросом (подставьте свои коды и версии):

```bash
mongo --port 27117 ace --eval 'db.device.find({$or:[{model:{$in:["U7LR","U7LT"]},version:{$ne:"6.8.2.15592"}},{model:{$in:["BZ2","BZ2LR"]},version:{$ne:"4.3.28.11361"}}]},{_id:0,name:1,ip:1,model:1,version:1,state:1}).forEach(function(d){print(d.ip + "  " + d.model + "  " + d.version + "  state=" + (d.state || "-") + "  " + (d.name || "-"))})'
```

**Шаг 2б. Отсеять точки, которых нет в сети.** Прошивка устройства, которое выключено или демонтировано, — пустая трата времени: Custom Upgrade уйдёт в `Provisioning`/`Failed`. Статус и время последнего контакта видны в базе (`state: 1` — подключена, `uptime` — сколько секунд на связи, `last_seen` — эпоха в миллисекундах):

```bash
mongo --port 27117 ace --eval 'db.device.find({version:{$ne:"6.8.2.15592"}},{_id:0,name:1,ip:1,mac:1,model:1,version:1,state:1,uptime:1,last_seen:1,adopted:1,disabled:1}).forEach(function(d){d.last_seen = d.last_seen ? new Date(d.last_seen).toISOString() : "-"; printjson(d)})'
```

`last_seen` старше нескольких часов и `state` не `1` — точка не в сети: сначала питание/PoE и доступность по сети, потом прошивка. Записи о физически заменённых или снятых устройствах удаляйте через `Forget`, иначе они вечно висят в аудите с устаревшей версией.

**Шаг 2. Понять, что реально обновляется.** Сравните `version` из шага 1 с последним release в справочнике кодов [references/unifi-firmware-platform-codes.md](../../references/unifi-firmware-platform-codes.md) (собирается автоматически job `catalog`, ~625 кодов). Из корня репозитория:

```bash
grep -E '^\| (U7LR|U7LT|BZ2|BZ2LR) \|' references/unifi-firmware-platform-codes.md
```

Ориентиры соответствия кодов моделям (сверяйте со своим `model`): `BZ2`/`BZ2LR` — UAP/UAP-LR, `U2IW` — UAP-AC-In-Wall, `U7PG2` — UAP-AC-Pro (gen2), `U7LT` — UAP-AC-Lite, `U7LR` — UAP-AC-LR, `U7MP`/`U7MSH` — UAP-AC-M / M-Pro, `U7NHD` — UAP-nanoHD, `U7HD`/`U7SHD` — UAP-AC-HD / SHD, `U7IW` — UAP-AC-In-Wall v2, `U6ENT` — U6-Enterprise, `U6EXT` — U6-Extender, `U6IW` — U6-In-Wall, `UAL6` — U6-Lite, `UALR6` — U6-LR, `UAPL6` — U6-Plus, `UAM6` — U6-Mesh; коммутаторы `USL8A`/`USL16P`/`USL24P`/`US24P250`, шлюзы `UGW3`/`UGW4`/`UXG`/`UXGPRO`, консоли `UDM`/`UDMPRO`.

Точки, у которых `version` уже равен последнему release, обновлять не нужно. Для старых UAP/UAP-LR это `4.3.28+11361` — линия EOL, свежее Ubiquiti не выпускает, и Web UI апдейт им не предложит.

**Шаг 3. Зазеркалировать `.bin`.** Файл скачивает раннер GitHub (IP вне РФ) с `fw-download.ubnt.com`, сверяет sha256 из API Ubiquiti и публикует ассет в релизе [`unifi-ap-firmware`](https://github.com/m0xvi/manualISASIS/releases/tag/unifi-ap-firmware). Два равнозначных способа запуска:

- вписать коды в [references/ap-firmware-wanted.txt](../../references/ap-firmware-wanted.txt) (один код на строку, `#` — комментарий) и запушить: push сам запускает job `firmware`;
- либо `Actions → fetch-unifi-ap-firmware → Run workflow`, поле `platforms` = коды через запятую.

Ветку прошивки можно ограничить суффиксом `:MAJOR` (`U7LR:6`, `BZ2LR:4`). Имя ассета — `<КОД>-<версия>.bin`, например `U7LR-6.8.2.bin`; в summary запуска печатаются готовые `curl`-команды. Резолвинг кода трёхстадийный (точное совпадение `platform` → подстрока в `platform` → подстрока в `product`), поэтому короткий код не «съедает» длинный: `BZ2` возьмёт именно `BZ2`, а не `BZ2LR`.

**Шаг 4. Проверить ассеты и digest** (GitHub сам считает sha256 загруженного файла — он должен совпасть с `sha256_checksum` из справочника):

```bash
gh release view unifi-ap-firmware --repo m0xvi/manualISASIS --json assets --jq '.assets[] | "\(.name)\t\(.size)"'
gh api repos/m0xvi/manualISASIS/releases --jq '.[] | select(.tag_name=="unifi-ap-firmware") | .assets[] | "\(.name)\t\(.digest)"'
```

**Шаг 5. Скачать на сервер контроллера и сверить сумму:**

```bash
mkdir -p ~/firmware && cd ~/firmware
curl -fL -O https://github.com/m0xvi/manualISASIS/releases/download/unifi-ap-firmware/U7LR-6.8.2.bin
sha256sum U7LR-6.8.2.bin
```

**Шаг 6. Раздать файл точкам по HTTP** — в отдельной сессии, терминал останется занят до конца работ:

```bash
cd ~/firmware && python3 -m http.server 8081
```

> ⚠️ **Не используйте порт `8080`** — он занят контроллером (порт информирования устройств); заняты также `8443`, `8444`, `8843`, `8880`. Берите `8081`/`9090`.

**Шаг 7. Убедиться, что точка видит файл** — обязательно, если она в другой подсети/VLAN:

```bash
ssh ubnt@<IP-точки> "wget -q -O /dev/null http://<IP-контроллера>:8081/U7LR-6.8.2.bin && echo REACHABLE"
```

Не появилось `REACHABLE` — между VLAN закрыт порт `8081` до контроллера: откройте его на межсетевом экране или идите путём «SSH/SCP офлайн» из 4.2.

**Шаг 8. Custom Upgrade — строго по одной точке.** `Devices` → точка → шестерёнка → `Manage Device` / `Manual Firmware Update` → **Custom Upgrade** → URL `http://<IP-контроллера>:8081/U7LR-6.8.2.bin`. Статус `Upgrading…` → `Connected` занимает 5–10 минут, точка перезагружается сама; проверьте Wi-Fi и клиентов, только потом берите следующую.

Очерёдность: сначала малозначимая точка (комната, подсобка, резервная), затем коридоры и этажи, в конце — ресепшн, конференц-залы и «серверные» AP. Не начинайте, пока в зале мероприятие.

**Шаг 9. Контроль после каждой точки** — версия в базе должна смениться (команда из шага 1). Целевые значения для нашего примера: `6.8.2.15592` у `U7LR`/`U7LT` и `4.3.28.11361` у `BZ2LR`.

**Шаг 10. Уборка:** `Ctrl+C` в сессии с `http.server`, затем — по желанию — удалить публичное зеркало:

```bash
gh release delete unifi-ap-firmware --repo m0xvi/manualISASIS --yes
```

> **Один бинарник на целое семейство кодов.** Ubiquiti публикует идентичные файлы для родственных платформ: у `6.8.2+15592` sha256 `3cf8ebe7…` и размер 8 004 245 B общие для `U7IW`, `U7LR`, `U7LT`, `U7MP`, `U7MSH`, `U7PG2`, `U7UKU` (wave-2 UAP-AC), а у `4.3.28+11361` sha256 `255736db…` и 7 252 057 B — для `BZ2`, `BZ2LR`, `U2O`, `U5O`. Следствия: одним файлом прошивается всё семейство (в реальном прогоне `U7LR-6.8.2.bin` обновил и `U7LR`, и `U7LT`), а для старых UAP/UAP-LR новых прошивок больше нет.

### 4.2 Альтернативные пути

**Прямая ссылка релиза GitHub в Custom Upgrade.** Шаги 5–6 можно пропустить и вставить в Custom Upgrade URL самого релиза (`https://github.com/m0xvi/manualISASIS/releases/download/unifi-ap-firmware/U7LR-6.8.2.bin`) — тогда файл качает точка напрямую. Требует у точек выхода в интернет и доступности `github.com`/`objects.githubusercontent.com` у провайдера. **На реальном парке не проверялось**: точки стояли за маршрутизацией, использовался локальный HTTP (4.1).

**Кнопка Update в Web UI.** Работает только когда доступен `fw-download.ubnt.com`: `Devices` → точка → **Update** → `Upgrading…` → `Connected`. Из РФ — `403`/`451`, и обновление контроллера до 8.x этого не меняет: прошивку качает не браузер, а контроллер и сама точка.

**Кэш контроллера.** `Settings → System → Advanced → Device Update Cache` показывает `Available` и `Cached Updates`; уже скачанный контроллером файл лежит в `/usr/lib/unifi/dl/firmware/`. Если прошивка там есть, кнопка Update сработает и без интернета.

![Device Update Cache: Available / Cached Updates](../../assets/network/unifi/03-device-update-cache.png)

**SSH `upgrade <URL>`.** Официальный способ Ubiquiti («UniFi — Advanced Updating Techniques»). URL может вести на локальный HTTP из шага 6 или напрямую на `dl.ui.com`, если он у вас открывается:

```bash
ssh ubnt@<IP-точки>
upgrade http://<IP-контроллера>:8081/U7LR-6.8.2.bin
```

Логин по умолчанию `ubnt`, пароль — из `Settings → Site → Device Authentication` (либо ваш SSH-ключ, если он разослан на точки). Однострочный вариант: `ssh ubnt@<IP-точки> "upgrade <URL>"`.

![SSH-обновление точки: upgrade <URL> → Scheduling firmware upgrade](../../assets/network/unifi/04-ssh-upgrade-terminal.jpg)

**SSH/SCP офлайн — самый надёжный, когда HTTP до точки не добивает.**

```bash
ssh ubnt@<IP-точки> "df -h /tmp"
scp U7LR-6.8.2.bin ubnt@<IP-точки>:/tmp/fwupdate.bin
ssh ubnt@<IP-точки> "syswrapper.sh upgrade2 &"
```

В `/tmp` должно влезать ~30 МБ. Точка перезагрузится сама, не снимайте питание 5–10 минут.

**Прямое скачивание с `dl.ui.com`** (если ваш провайдер не отдаёт `451`). Целевую версию подсказывает контроллер (`Device Update Cache → Available Updates`), точное имя файла — страница `community.ui.com/releases` (правый клик по ссылке загрузки → «Copy link address»). Встречаются два шаблона пути: `.../firmware/<МОДЕЛЬ>/<версия>/<ПЛАТФОРМА>.<версия>.bin` и `.../firmware/<МОДЕЛЬ>/v<версия>/<МОДЕЛЬ>.<платформа>.v<версия>.<сборка>.bin`.

```bash
curl -sI https://dl.ui.com/unifi/firmware/U7PG2/6.6.77/ | head -1
curl -o ~/U7PG2.bin https://dl.ui.com/unifi/firmware/U7PG2/<версия>/<имя-файла>.bin
```

![Страница загрузки прошивки UniFi (dl.ui.com)](../../assets/network/unifi/05-firmware-download-page.jpg)

> Команды копируйте **по одной и без комментариев** (`# …`): в `zsh` строка-комментарий ломает следующую команду.

---

## 5. Проверка и откат

**После каждого шага проверяйте:**

```bash
dpkg -l unifi | tail -1
dpkg -l mongodb-org-server | tail -1
systemctl status unifi --no-pager | head -5
sudo journalctl -u unifi -n 50 --no-pager
```

Ожидаемые значения после апгрейда на 8.x (реальный прогон 16.11.2026, Ubuntu 20.04, было 7.2.97):

- `ii  unifi  8.5.6-…` — версия из целевой;
- `active (running)` у `unifi.service`; первый запуск после миграции долгий;
- MongoDB может остаться на старой версии (**3.6** или **4.4** в реальном прогоне) — это норма: UniFi 8.1–8.5 поддерживают до 7.0, но не требуют её, скрипт цепочку не гонит, если минимум (3.6) выполнен. Помните, что 3.6/4.4 давно EOL — планируйте MongoDB 7.0 вместе с переездом на Ubuntu 22.04+;
- Java: `ii openjdk-17-jre-headless` (или `temurin-17-jre`); старые 8/11 скрипт предлагает снести отдельным вопросом;
- `systemctl cat unifi | grep -i dbpath` на 8.5.6 **не печатает ничего** — юнит больше не несёт эту строку, данные остались в `/usr/lib/unifi/data` (бэкапы скрипта — в `/usr/lib/unifi/data/backup/glennr-unifi-backups/`). Фактический путь базы смотрят по процессу: `ps aux | grep mongod | grep -o -- '--dbpath [^ ]*' | head -2`;
- в хвосте журнала нет `ERROR`/`FATAL`.

- Контроллер открывается: `https://<IP>:8443` (первый запуск после апгрейда идёт дольше обычного — дождитесь полной загрузки, не перезапускайте).
- Все AP в статусе `Connected`.
- Клиенты подключаются к Wi-Fi.
- Версии совпадают с целевыми: у контроллера — `dpkg -l unifi`, у точек — `mongo --port 27117 ace --eval 'db.device.find({}, {_id:0, name:1, model:1, version:1, ip:1}).forEach(function(d){print(d.ip + "  " + d.model + "  " + d.version + "  " + (d.name || "-"))})'` (раздел 4.1, шаги 1 и 9).

**Откат контроллера:**

1. Верните прежний пакет (если старый `.deb` сохранён): `sudo dpkg -i ~/e1f2-debian-7.2.97-*.deb`.
2. Остановите контроллер: `sudo systemctl stop unifi`.
3. Восстановите `.unf` через `Settings → System → Backups → Restore` (или `Upload & Restore`).
4. Либо верните снапшот VM / восстановите MongoDB из дампа.

> ⚠️ Откат версии UniFi **не** откатывает схему базы данных: после запуска 8.x вернуться на 7.x «просто так» не получится — только восстановлением из `.unf`/дампа. Поэтому бэкап делается до первого шага, а лестница версий проходится по одному шагу с проверкой.

**Откат точки:** залейте предыдущую `.bin` тем же Custom Upgrade из раздела 4.1 (URL на файл старой версии), либо путём «SSH/SCP офлайн» из раздела 4.2. Поэтому старую прошивку из `~/firmware` не удаляйте, пока не убедитесь, что новая работает.

---

## 6. Частые ошибки

| Симптом | Причина | Решение |
|---|---|---|
| `apt update` → `403` на `ui.com/downloads/unifi/debian` | RU IP заблокирован Ubiquiti **и** репозиторий больше не обновляется (пакеты не публикуются после 10.0.x) | `apt`-путь заброшен для всех: ставьте `.deb` напрямую (раздел 3, Способ 2/3) |
| `apt install --only-upgrade unifi` → `Unable to locate package` / не находит новую версию | В репозитории нет индекса `Packages` | То же: прямой `.deb` с `dl.ui.com` |
| Скрипт Glenn R. удалил сам себя и снова скачал битый файл | Локальная версия скрипта ниже актуальной → самообновление с `get.glennr.nl` | `sed -i '5s/9\.2\.6/9\.9\.9/' unifi-update.sh`, затем `bash -n` и запуск (раздел 3, Способ 3, п. 2) |
| `bash: unifi-update.sh: No such file or directory` при новом запуске | Второе самоудаление: в финале прошлого запуска на `keep the script on your system after completion?` ответили `N` | Не ошибка. Заново: `curl -sO https://raw.githubusercontent.com/Primitiv0/unifi-installer-updater/main/unifi-update.sh`, патч версии, `bash -n`, запуск; в финале отвечать `Y` |
| `Something went wrong during running apt-get update!` внутри скрипта Glenn R. (повторяется 3 раза) | `apt update` спотыкается о мёртвый репозиторий UniFi (403/451 из РФ) и репозиторий MongoDB 4.4 с истёкшим ключом; скрипт продолжает работу | Не фатально, если целевые пакеты ставятся из живых репо: проверьте `dpkg -l openjdk-17-jre-headless`. После апгрейда уберите мёртвые списки из `/etc/apt/sources.list.d/` в отдельную папку и сделайте `sudo apt update` |
| Скрипт «висит» сразу после баннера `Thank you for using my Easy Update Script :-)`, курсор мигает | Молчаливые шаги старта: `systemctl stop unattended-upgrades` ждёт застрявшую службу (часто после прерванных запусков), или DNS-проверка `check_dns` долго таймаутится на заблокированных `ui.com`/`ubnt.com`, или ждётся dpkg-lock от осиротевшего `apt` | Вторая сессия: `pstree -p $(pgrep -f unifi-update.sh \| head -1)`. В первой — `Ctrl+C` (на этом этапе ничего не менялось). Затем: `systemctl kill -s SIGKILL unattended-upgrades`, `systemctl reset-failed`, `systemctl disable unattended-upgrades`; убить осиротевшие `apt`/`dpkg`, при пустых процессах снять lock-файлы и `sudo dpkg --configure -a`; запустить заново. Пауза 3–4 минуты с последующим выводом = это `check_dns`, просто медленно |
| Скрипт предлагает 10.x, а UniFi потом не стартует | UniFi 10.1+ требует Java 25; `openjdk-25` в Ubuntu 20.04 нет | Поставьте `temurin-25-jre` из `apt.glennr.nl/repo focal temurin/25` (раздел 7.3) либо зафиксируйте версию: `--custom-url https://dl.ui.com/unifi/8.5.6/unifi_sysvinit_all.deb` |
| Custom Upgrade висит в `Provisioning` или заканчивается `Failed`, хотя URL с `.bin` открывается | Точка не в сети: выключена, снята, недоступен её VLAN; в базе `state` не `1`, `last_seen` устарел | Проверить статус запросом из шага 2б, `ping <IP-точки>`; сначала вернуть устройство в сеть, потом прошивать. Для снятых точек — `Forget` |
| Точка, которую уже прошивали, снова на старой версии | Устройство сбрасывали до заводских, физически заменяли (в базе осталась запись с прежним именем) или оно было недоступно во время прогона | Сверьте `ip`/`mac` записи с фактическим устройством: `mongo --port 27117 ace --eval 'db.device.find({name:\"<имя>\"},{_id:0,name:1,mac:1,ip:1,version:1})'`; прошейте заново, а запись-двойник удалите через `Forget` |
| `sha256sum: <файл>: No such file or directory` после `curl -fL -o ~/…` | В контрольной строке имя без пути, а `sha256sum -c` ищет файл в текущем каталоге; под `sudo su` `~` = `/root` | Полный путь в обеих командах; перепроверить скачанный файл: `sha256sum /root/unifi_10.6.109.deb` (раздел 7.5) |
| `curl -sI https://dl.ui.com/...` → `HTTP/2 451` | Гео-блок «Unavailable For Legal Reasons» на стороне провайдера | Путь через `dl.ui.com` закрыт: архив Glenn R. через `--custom-url` (раздел 3, Способ 3, п. 3) или `file://` (п. 5) |
| Скачивание `.deb` внутри скрипта → `403` на `fw-download.ubnt.com` | Скрипт дошёл до третьего источника из четырёх; первые два — `dl.ui.com` | Проверьте `curl -sI https://dl.ui.com/unifi/8.5.6/unifi_sysvinit_all.deb`; если `403`/`451` — ссылка из архива `api.glennr.nl` (раздел 3, Способ 3) |
| MongoDB 7.0/8.0 не устанавливается или падает при старте | CPU без AVX (или виртуалка без проброса AVX) | `grep -o -m1 avx /proc/cpuinfo`; пусто → оставайтесь на MongoDB 4.4 и UniFi ≤ 8.0.x |
| `EXPKEYSIG ... MongoDB 4.4 Release Signing Key` | Ключ репозитория MongoDB 4.4 истёк, репо отключено | Не чинить 4.4 — переходите на MongoDB 7.0/8.0 через Glenn R. скрипт |
| `apt update` → `Cannot initiate the connection to ru.archive.ubuntu.com:80 (2a02:6b8::183) - connect (101: Network is unreachable)` и `E: The repository ... no longer has a Release file` | DNS-синкхол: `ru.archive.ubuntu.com` резолвится в чужой IPv6-адрес (`2a02:6b8::183` — Yandex), а IPv6 на сервере не маршрутизируется. Записи `ru.archive` в `sources.list` — дубликаты рабочих `archive.ubuntu.com` | Найти: `grep -rn ru.archive /etc/apt/sources.list /etc/apt/sources.list.d/`. Закомментировать: `sudo sed -i 's\|^\\(deb.*ru\\.archive\\.ubuntu\\.com.*\\)\|#\\1\|' /etc/apt/sources.list`. Убрать IPv6 из apt: `echo 'Acquire::ForceIPv4 "true";' \| sudo tee /etc/apt/apt.conf.d/99force-ipv4`. Затем `sudo apt update` |
| `Temporary failure resolving 'security.ubuntu.com'` / `'packages.adoptium.net'`, хотя `archive.ubuntu.com` даёт `Hit` | Нестабильный резолвер: часть запросов отваливается по таймауту, сами домены не заблокированы (в следующем прогоне могут ответиться) | Диагностика: `resolvectl status \| head -30`, `cat /etc/resolv.conf`, `getent hosts security.ubuntu.com` (несколько раз подряд). Лечение: прописать надёжные DNS (`1.1.1.1`, `8.8.8.8`) в netplan и `sudo netplan apply`. Репозиторий Adoptium (`/etc/apt/sources.list.d/glennr-packages-adoptium.list`) можно отключить, если нужная Java уже стоит |
| Кнопка Update на AP не ожила после обновления контроллера до 8.x | Прошивку качает не браузер, а контроллер и сама точка — с `fw-download.ubnt.com` (`403`) и `fw-update.ui.com`; версия приложения на это не влияет | Зеркало `.bin` в релизе этого репозитория + Custom Upgrade или SSH `upgrade <URL>` (раздел 4, «Зеркало прошивок через GitHub Actions») |
| `No such file or directory` на `/var/lib/unifi/data/backup/` | Разные поколения пакета кладут данные в разные места: 7.x — `/var/lib/unifi/data`, 8.x — `/usr/lib/unifi/data` | На 8.5.6 `systemctl cat unifi \| grep dbpath` пустой — путь смотрите по процессу: `ps aux \| grep mongod \| grep -o -- '--dbpath [^ ]*'`, либо ищите бэкапы: `sudo find / -name '*.unf' -newermt '-1 day' 2>/dev/null` |
| `mongodump` → `connection refused` | MongoDB контроллера на порту 27117, или `unifi` остановлен | `mongodump --port 27117 ...`, не останавливать `unifi` перед дампом |
| `dpkg: cannot access archive 'unifi_sysvinit_all.deb'` | Файл называется иначе | `ls ~/`, `dpkg-deb -f <файл> Package Version`, установка по `*` |
| `bash: line 1: !DOCTYPE` от Glenn R. | Скачали HTML-страницу `glennr.nl/s/...`, а не скрипт | `curl -sO https://get.glennr.nl/unifi/update/unifi-update.sh && bash unifi-update.sh` |
| `line 391: syntax error: unexpected end of file` | Файл `unifi-update.sh` скачался оборванным | Удалить файл, скачать заново; проверить `bash -n unifi-update.sh`; если `get.glennr.nl` режет — зеркало GitHub или VPN |
| `apt` ищет пакеты `#`, `если`, `попросит` | Вставлена строка с комментарием (особенно в `zsh`) | Не вставляйте комментарии в терминал; `apt -f install` — отдельной строкой без `#` |
| `zsh: command not found: #` | Вставлена строка-комментарий `# ...` | Комментарии — только в мануал, в консоль — только команды |
| Кнопка Update на AP не работает | `fw-download.ubnt.com` → `403` | Custom Upgrade или SSH/SCP (раздел 4) |
| После обновления нет доступа | Вход только через UI.com SSO | Зайдите локальным Super Admin |
| Контроллер не стартует после обновления | Несовпадение MongoDB | Обновите MongoDB до 7.0/8.0, смотрите `journalctl -u unifi` |
| Все AP перезагрузились разом | Включены автообновления | Выключите в `Settings → System → Updates` перед работой |
| Точка не обновляется по Custom Upgrade | Неверный URL / файл не в кэше / порт занят контроллером | Проверьте `/usr/lib/unifi/dl/firmware/`, доступность HTTP и что порт не `8080`/`8443`/`8843`/`8880` — они у контроллера |
| Прошивка по `upgrade <URL>` не качается | Точка ходит на `fw-download.ubnt.com` (заблокирован) или URL неверный | Берите прямую ссылку `dl.ui.com/unifi/firmware/...` с `community.ui.com/releases` (раздел 4, Способ 1б) |

## 7. Переход на 10.6.109 и жизнь после standalone

### 7.1 Факты (проверено в ноябре 2026)

| Что | Значение |
|---|---|
| Актуальная версия standalone-приложения | **10.6.109** (23.10.2026). Проверка: `curl -s https://api.glennr.nl/api/network-latest?version=latest` |
| Последний релиз отдельного Network Application | **10.6** (анонс Ubiquiti от 18.09.2026). Network 11+ выходит только для **UniFi OS Server** (нужен UniFi OS Server 6.0) и для консолей; 10.6 — также последняя ветка, которая управляет legacy USG |
| Требования `.deb` 10.6.109 (control-файл пакета) | **Java 25**, **MongoDB ≥ 3.6.0 и < 8.1.0** |
| Java 25 на Ubuntu 20.04 | `openjdk-25` в архиве Ubuntu для focal нет, но **`temurin-25-jre` есть**: официальный репозиторий Adoptium `packages.adoptium.net/artifactory/deb focal/main` (проверено — ставится `25.0.5.1.0+2-0`) и, как запасной вариант, репозиторий Glenn R. `apt.glennr.nl/repo focal temurin/25` (`25.0.5.0.0+8-1`, сборка под glibc 2.31 — как раз focal). Easy Update Script подключает репозиторий Glenn R. сам, когда нужной Java нет в дистрибутиве |
| Ваша MongoDB 3.6.8 | Проходит: минимум для UniFi 7.5+ — 3.6, максимум для 10.x — 8.0. Обновлять не обязательно (3.6 давно EOL; для 5.0+ нужен AVX или скомпилированный Glenn R. `mongod`) |
| Безопасность | Бюллетени Ubiquiti **066** (02.07.2026) и **067** (26.08.2026): Network Application **≤ 10.3.58** и **≤ 10.4.57** уязвимы — path traversal в self-hosted-инстансах (CVE-2026-54405, 8.7), Improper Access Control (CVE-2026-55114, 8.8; CVE-2026-55118, 8.3; CVE-2026-55113), Incorrect Authorization (CVE-2026-56842, 7.5). Исправлено в 10.4.57 и 10.5.67, то есть **8.5.6 под оба бюллетеня попадает** |
| Точки доступа | Ограничений нет: минимум для UAP/USW — 4.0.9, для U6 — 5.29.0. Ваши `U7LR`/`U7LT` на 6.8.2 и `BZ2`/`BZ2LR` на 4.3.28 подходят |

### 7.2 Два маршрута

| Маршрут | Суть | Плюс | Минус |
|---|---|---|---|
| **A. 8.5.6 → 10.6.109 на текущей Ubuntu 20.04** | Ставим `temurin-25-jre` из репозитория Glenn R., затем `.deb` 10.6.109 (его скриптом или из зеркала этого репозитория) | Один вечер работы, переноса нет, MongoDB не трогаем, бюллетени 066/067 закрыты | focal — EOL с мая 2025; официально Ubiquiti для legacy Network Server поддерживает Ubuntu 22.04+; сама ветка 10.6 тупиковая |
| **B. Переезд на Ubuntu 24.04** | Новая машина/VM: либо legacy Network Application 10.6.109, либо **UniFi OS Server** и восстановление `.unf` | Поддерживаемая ОС, открыт путь в Network 11+ | Отдельная работа: IP и inform-адрес для точек, порты, бэкап/восстановление, проверка всего парка |

Реалистичный план: **сначала A** (закрыть уязвимости сейчас), **потом B** в спокойном окне — и сразу на UniFi OS Server, потому что legacy-ветка закончилась на 10.6.

### 7.3 Маршрут A по шагам

1. Свежий бэкап — раздел 2 (минимум `.unf` через Web UI, лучше плюс `mongodump`). Прыжок 8.5.6 → 10.6.109 большой, без бэкапа дальше не идём.

2. Java 25. Сначала посмотрите, нет ли её уже в подключённых репозиториях: **официальный репозиторий Adoptium отдаёт `temurin-25-jre` и для focal** (`https://packages.adoptium.net/artifactory/deb focal/main`), так что репозиторий Glenn R. может не понадобиться:

```
apt-cache policy temurin-25-jre
```

Если `Candidate:` не `N/A` — достаточно:

```
sudo apt update
sudo apt install -y temurin-25-jre
```

Если пакета нет (репозиторий Adoptium не подключён или недоступен), добавьте репозиторий Glenn R.:

```
sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://get.glennr.nl/apt/keys/glennr-apt-public-ed25519.asc | sudo gpg --dearmor --yes -o /etc/apt/keyrings/glennr-apt-public-ed25519.gpg
echo "deb [ arch=amd64 signed-by=/etc/apt/keyrings/glennr-apt-public-ed25519.gpg ] https://apt.glennr.nl/repo focal temurin/25" | sudo tee /etc/apt/sources.list.d/glennr-temurin-25.list
sudo apt update
sudo apt install -y temurin-25-jre
```

`java -version` на этом шаге может по-прежнему печатать `17.0.15` — это нормально: альтернативу переключит postinst пакета UniFi (`Attempting to set Java home to supported version - 25`). Если `apt update` ругается на `ru.archive.ubuntu.com` или IPv6 — сначала раздел 6, строки про DNS-синкхол и `Acquire::ForceIPv4`.

3. Обновление приложения. Вариант 1 — скрипт Glenn R. (сам разберётся с Java и MongoDB, предложит бэкап):

```
curl -sO https://get.glennr.nl/unifi/update/unifi-update.sh && bash unifi-update.sh
```

Вариант 2 — `.deb` из зеркала этого репозитория (нужен, если `dl.ui.com` и `fw-download.ubnt.com` снова отдадут `451`/`403`). **Контрольную сумму проверяйте до установки и по полному пути** — под `sudo su` файл уходит в `/root`, а `sha256sum -c` ищет имя из контрольной строки в текущем каталоге:

```
curl -fL -o /root/unifi_10.6.109.deb https://github.com/m0xvi/manualISASIS/releases/download/unifi-10.6.109/unifi_10.6.109.deb
echo "bbbd514b786c27bfc13c2e075e0ecd3b279dab12aa80077b4b351c3501662bf2  /root/unifi_10.6.109.deb" | sha256sum -c -
sudo systemctl stop unifi
sudo dpkg -i /root/unifi_10.6.109.deb
sudo apt -f install -y
sudo systemctl start unifi
```

4. Проверка:

```
dpkg -l unifi | tail -1
java -version
systemctl is-active unifi
journalctl -u unifi -n 50 --no-pager
ps aux | grep mongod | grep -o -- '--dbpath [^ ]*'
grep -iE "error|exception|mongo" /usr/lib/unifi/logs/server.log | tail -30
```

и вход в `https://<IP-контроллера>:8443`: версия 10.6.109, все точки на месте, статус Connected. Первый запуск после большого прыжка идёт дольше обычного (миграция данных) — не перезагружайте сервис в первые минуты.

5. Закрепите результат:

```
sudo apt-mark hold unifi
rm -f /root/unifi_10.6.109.deb
df -h /
```

`apt-mark hold` страхует от неожиданной замены пакета при будущих `apt upgrade`; 10.6 — последняя standalone-ветка, выше неё для этой схемы установки всё равно ничего нет. Баннер «Upgrade to UniFi OS Server» в интерфейсе — информационный, закрывать его не нужно. Автообновление прошивок держите выключенным (`Settings → System → Updates`), а прошивки качайте из зеркала (раздел 4.1) — `fw-download.ubnt.com` из РФ по-прежнему `403`.

6. Сразу после проверки сделайте **новый `.unf`-бэкап** (раздел 2) — это точка отсчёта для 10.6.109; предобновленческий бэкап не удаляйте минимум месяц.

7. Откат, если приложение не поднялось:

```
sudo systemctl stop unifi
sudo apt-mark unhold unifi
sudo apt install -y --allow-downgrades unifi=8.5.6-27036-1
sudo systemctl start unifi
```

либо `.deb` из релиза [`unifi-8.5.6`](https://github.com/m0xvi/manualISASIS/releases/tag/unifi-8.5.6) плюс восстановление `.unf`. Если после отката MongoDB не стартует на старых данных — смотрите `journalctl -u mongod`: причина почти всегда в том, что Mongo успела обновиться; лечится возвратом версии `mongodb-org-server`/`mongodb-server`.

### 7.4 Маршрут B: требования UniFi OS Server

| Требование | Значение |
|---|---|
| ОС | **Ubuntu 24.04+** или Debian 13+ (формально — любой systemd-дистрибутив с glibc 2.31+, но см. строку про podman) |
| Podman | **≥ 4.9.3** плюс `slirp4netns ≥ 1.2`. На Ubuntu 22.04 в архиве podman 3.4.4 — установщик отказывает, поэтому цель именно 24.04 |
| Ресурсы | x86-64 или ARM64, 2 GB RAM минимум (лучше 4 GB), 10 GB диска по документации |
| Место, которое проверяет сам установщик | **15 GB свободно в `/home`**, 1 GB в `/var/lib/uosserver`, 2 GB в `/tmp`, 2 GB в `/var/tmp` |
| Установка | `sudo apt-get update && sudo apt-get install -y podman slirp4netns uidmap` → установщик (~750 MB) с ui.com → сервис `uosserver` под systemd |
| Ограничения | Docker/Docker Compose не поддерживаются; управлять Cloud Gateways (UDM/UCG) нельзя — для шлюза нужен UXG |

Порядок переезда: ставим UniFi OS Server на новую машину → восстанавливаем `.unf` → **отдаём новой машине прежний IP** после выключения старой, чтобы точкам не пришлось менять inform-адрес → проверяем весь парк (29 точек: `Connected`, версии прошивок, клиенты) → старую машину держим выключенной неделю как откат. Порты UniFi OS Server отличаются от legacy-набора: перед включением сверьтесь с официальной таблицей required ports и убедитесь, что на новой машине они свободны.

### 7.5 Проверено на практике (декабрь 2026)

Маршрут A выполнен на сервере с Ubuntu 20.04.3: `unifi 8.5.6-27036-1` → **`10.6.109-36013-1`**, сервис `active`, **MongoDB осталась 3.6.8** (её не трогали), Java переключилась на Temurin 25 (`25.0.5.1.0+2-0` из репозитория Adoptium) автоматически — силами postinst. Вывод `dpkg -i` при этом выглядит так, и это норма:

```
Previous setting (UniFi 8.5.6) is found.
Unpacking unifi (10.6.109-36013-1) over (8.5.6-27036-1) ...
<13>unifi: Attempting to set Java home to supported version - 25
update-alternatives: using /usr/lib/jvm/temurin-25-jre-amd64/bin/java to provide /usr/bin/java (java) in manual mode
<13>unifi: Try to create postgres user 'unifi_network_admin' to be sure that it exists
```

Строка про `postgres` — подготовка пакета к будущей миграции хранилища; если PostgreSQL на сервере не установлен, сообщение ни на что не влияет. Убедиться: `dpkg -l | grep -i postgres`.

Грабли, которые всплыли по ходу реального апгрейда:

| Что случилось | Причина | Как правильно |
|---|---|---|
| `sha256sum: unifi_10.6.109.deb: No such file or directory`, хотя `curl` скачал 140M и `dpkg -i` отработал | Под `sudo su` `~` — это `/root`, а контрольная строка содержала имя без пути: `sha256sum -c` ищет его в текущем каталоге. Файл при этом **остался непроверенным** | Полный путь и в `curl -o`, и в контрольной строке (раздел 7.3, шаг 3); после установки проверить задним числом: `sha256sum /root/unifi_10.6.109.deb` |
| `java -version` сразу после `apt install temurin-25-jre` печатает `17.0.15` | `update-alternatives` держит Java 17 приоритетной, переключает её postinst пакета UniFi | Не чинить вручную; проверять `java -version` уже после `dpkg -i` — должно быть `25.0.5` |
| `apt install temurin-25-jre` тянет пакет с `packages.adoptium.net`, хотя подключали репозиторий Glenn R. | Оба репозитория содержат `temurin-25-jre`, apt берёт версию выше | Норма; репозиторий Glenn R. нужен только там, где Adoptium недоступен |
| В логе `unifi` после старта много строк `RollingFileAppender[remote_log] ... layout as a sub-component` | Предупреждения logback про логи устройств, на работу не влияют | Игнорировать; смотреть на `systemctl is-active unifi` и на `server.log` |

---

*Источники: документация Ubiquiti и Security Advisory Bulletins 066/067, форум ubnt.su / forum.nag.ru, блог telecom-sales.ru, код Glenn R. `unifi-update.sh` (функции `java_required_variables`, `add_glennr_repo`, `get_mongo_version_max`), Release-файл `apt.glennr.nl/repo/dists/focal` (компоненты `mongod/5.0 mongod/6.0 mongod/7.0 mongod/8.0 temurin/25`), метаданные `api.glennr.nl` для 10.6.109. Проверено: ноябрь 2026.*
