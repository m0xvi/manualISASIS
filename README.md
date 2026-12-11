# manualISASIS — База знаний IT

Краткие практические мануалы: открыть → выполнить → готово. Без воды.

## Как пользоваться

1. Найдите тему в оглавлении ниже.
2. Откройте мануал — в начале каждого есть своё оглавление.
3. Выполняйте шаги по порядку.

## Оглавление

### Сеть / Wi-Fi

| Мануал | Что внутри |
|---|---|
| [UniFi: бэкап и обновление на Ubuntu Server](manuals/network/unifi-ubuntu-backup-and-update.md) | Бэкап контроллера, обновление контроллера на Ubuntu, последовательное обновление точек доступа, ограничения для РФ, переход на 10.6.109 (Java 25 на focal) и переезд на UniFi OS Server |

### NAS / Файлы и синхронизация

| Мануал | Что внутри |
|---|---|
| [Синхронизация офисной папки Synology NAS: ноутбук (Windows) + Android](manuals/nas/synology-drive-office-sync.md) | Папка доступна только в локальной сети офиса: Synology Drive Server + папка группы, Synology Drive Client на ноутбуке (two-way, On-demand Sync, конфликты), задача «только скачивание» на Android, лимиты имён/путей/файлов, запрет «живых» баз и SMB+Drive на одних файлах, проверка готовности скриптами, план Б для доступа вне офиса (VPN/Tailscale/ShareSync) |

### Серверы / Linux

_Пока пусто — добавляйте новые мануалы в `manuals/server/`._

### Windows / Рабочие станции

| Мануал | Что внутри |
|---|---|
| [BGInfo через GPO: обои и разные конфигурации для групп](manuals/windows/bginfo-gpo-wallpaper.md) | Почему «залипает» чужая картинка, корректные пути и кэш обоев Windows, доставка через GPP, Security Filtering с учётом MS16-072, Item-Level Targeting, loopback, аналоги (Desktop Info, Rainmeter, PowerShell) |
| [Бэкап 1С (.dt) по расписанию: «через раз» и зависшие конфигураторы](manuals/windows/1c-dt-backup-task-scheduler.md) | Почему `1cv8 DESIGNER /DumpIB` зависает и работает через раз, `/DisableStartupDialogs`, имя файла без `%date%`, настройка задачи Планировщика, лицензии и `/UC`, готовые скрипты в `scripts/windows/` |
| [Тихий бекап нескольких баз 1С (.dt.zip) с уведомлением в Telegram](manuals/windows/1c-backup-dt-telegram.md) | Пакетная выгрузка нескольких локальных файловых баз 1С через `DESIGNER /DumpIB` без окон, автовыбор x64 `1cv8.exe`, корректное закрытие сессий, сжатие ZIP64 (> 2 ГБ), отчёт в Telegram через `socks5h`/`http` прокси, `Backup-1C.ps1` и `setup-scheduled-task.ps1` |

### Прочее

_Пока пусто._

## Структура репозитория

```
manualISASIS/
├── README.md              ← это оглавление
├── HISTORY.md             ← история запросов
├── manuals/               ← мануалы по категориям
│   ├── nas/               ← NAS, файлы, синхронизация
│   ├── network/           ← сеть и Wi-Fi
│   └── windows/           ← Windows Server и рабочие станции
├── assets/                ← скриншоты и схемы к мануалам
│   ├── nas/
│   └── network/
├── references/            ← справочники и входные данные workflow
├── scripts/               ← готовые скрипты к мануалам (без секретов)
│   ├── synology/
│   └── windows/
└── .github/workflows/     ← зеркала файлов Ubiquiti через GitHub Actions
```

## Зеркала файлов Ubiquiti (GitHub Actions)

Серверы Ubiquiti отдают российским IP `403`/`451`, поэтому нужные файлы скачивают раннеры GitHub (IP вне РФ), проверяют sha256 и публикуют в релизах репозитория. Сервер забирает их обычным `curl -fL` без VPN.

| Workflow | Что делает | Релиз | Входные данные |
|---|---|---|---|
| `fetch-unifi-deb.yml` | зеркалит `.deb` UniFi Network Application (`fw-download.ubnt.com` / архив `api.glennr.nl`) | [`unifi-10.6.109`](https://github.com/m0xvi/manualISASIS/releases/tag/unifi-10.6.109) (архив: [`unifi-8.5.6`](https://github.com/m0xvi/manualISASIS/releases/tag/unifi-8.5.6)) | `UNIFI_VERSION`, `EXPECTED_SHA256` в файле workflow |
| `fetch-unifi-ap-firmware.yml` | зеркалит прошивки устройств (`.bin`) с `fw-download.ubnt.com` | [`unifi-ap-firmware`](https://github.com/m0xvi/manualISASIS/releases/tag/unifi-ap-firmware) | [`references/ap-firmware-wanted.txt`](references/ap-firmware-wanted.txt) — коды платформ, по одному на строку |

Справочник кодов платформ и последних release-версий (≈625 строк, собирается автоматически job `catalog`): [`references/unifi-firmware-platform-codes.md`](references/unifi-firmware-platform-codes.md). Порядок действий описан в мануале: раздел 3, Способ 2 (контроллер), раздел 4.1 (точки) и раздел 7 (версия 10.6.109, маршруты A и B).

> Ассеты релизов публичные. После использования зеркало удаляют: `gh release delete <tag> --repo m0xvi/manualISASIS --yes`.

## Правила для новых мануалов

- Язык — русский, коротко, по делу.
- Каждый мануал: заголовок → оглавление → шаги → проверка результата.
- Скриншоты класть в `assets/<категория>/<тема>/`, в тексте ссылаться относительным путём.
- Готовые скрипты — в `scripts/<категория>/`, **без паролей и реальных путей заказчика**; секреты живут только на сервере.
- После добавления мануала: дописать строку в [HISTORY.md](HISTORY.md) и в оглавление выше.
