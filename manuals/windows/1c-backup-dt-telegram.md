# Тихий бекап нескольких баз 1С (.dt.zip) с уведомлением в Telegram (Windows Server 2022)

Пакетная выгрузка нескольких локальных файловых баз 1С:Предприятие 8 в `.dt` **без открытия окон 1С**, со сжатием в `.zip`, ротацией и сводным отчётом в Telegram через прокси (`http`, `socks5`, `socks5h`).

Готовые файлы в репозитории:
- [`scripts/windows/Backup-1C.ps1`](../../scripts/windows/Backup-1C.ps1) — основной скрипт;
- [`scripts/windows/Backup-1C.config.json.example`](../../scripts/windows/Backup-1C.config.json.example) — шаблон конфига (без секретов);
- [`scripts/windows/setup-scheduled-task.ps1`](../../scripts/windows/setup-scheduled-task.ps1) — регистрация ежедневной задачи в Планировщике.

> Подробная диагностика зависших конфигураторов и тонкостей Планировщика для одиночной базы — в соседнем мануале [Бэкап 1С (.dt) по расписанию](1c-dt-backup-task-scheduler.md).

## Оглавление

- [0. Почему открывалась оконная 1С и как работает тихий режим](#0-почему-открывалась-оконная-1с-и-как-работает-тихий-режим)
- [1. Развёртывание файлов и защита конфига](#1-развёртывание-файлов-и-защита-конфига)
- [2. Настройка Backup-1C.config.json](#2-настройка-backup-1cconfigjson)
- [3. Настройка Telegram и прокси для РФ](#3-настройка-telegram-и-прокси-для-рф)
- [4. Предпроверка и контрольный запуск](#4-предпроверка-и-контрольный-запуск)
- [5. Автозапуск через Планировщик задач](#5-автозапуск-через-планировщик-задач)
- [6. Проверка результата и контрольное восстановление](#6-проверка-результата-и-контрольное-восстановление)
- [7. Частые ошибки](#7-частые-ошибки)

---

## 0. Почему открывалась оконная 1С и как работает тихий режим

- Режим `1cv8.exe ENTERPRISE` **всегда** запускает клиентское GUI-приложение «1С:Предприятие», а ключ `/C` лишь передаёт строку в `ПараметрЗапуска` конфигурации и не выполняет произвольный код выгрузки.
- Тонкий клиент `1cv8c.exe` и стартер `1cestart.exe` вообще не содержат Конфигуратора и не умеют делать `.dt`.
- Единственный штатный способ тихо выгрузить `.dt` силами платформы — запуск толстого исполняемого файла **`1cv8.exe` в пакетном режиме Конфигуратора (`DESIGNER`)**:

```text
"C:\Program Files\1cv8\8.3.xx.xxxx\bin\1cv8.exe" DESIGNER /F"D:\1C\Accounting" /N"Администратор" /P"***" /DumpIB"D:\Backup\1C\Бухгалтерия\2026-12-02_02-00-00.dt" /Out"D:\Backup\1C\logs\1c_Бухгалтерия_2026-12-02_02-00-00.log" -NoTruncate /DisableSplash /DisableStartupDialogs /DisableStartupMessages
```

Что делает `Backup-1C.ps1`:

1. Сам находит самую свежую **64-битную** версию `1cv8.exe` по `[version]` (исключая `1cv8c.exe` и `1cestart.exe`).
2. При `Stop1CSessions: true` закрывает сеансы **только текущей базы** (проверка строгой границы пути `/F`, чтобы база `D:\1C\UT` не задела `D:\1C\UT_Test`): сначала штатно через `CloseMainWindow()`, а зависшие на диалогах подтверждения — через `Stop-Process -Force`.
3. Запускает `DESIGNER /DumpIB` с подавлением заставки и всех стартовых/модальных диалогов (`/DisableSplash /DisableStartupDialogs /DisableStartupMessages`) и жёстким таймаутом `DtTimeoutMinutes`.
4. Проверяет успех по **трём критериям**: код возврата `0` + ненулевой размер `.dt` + разбор файла `/Out` от 1С с автоопределением кодировки UTF-8 / Windows-1251 (если 1С отказала — точный текст причины из `/Out` попадает в лог и в сообщение Telegram).
5. Сжимает `.dt` → `.dt.zip` через `7z.exe` (если установлен 7-Zip) либо через потоковый `.NET System.IO.Compression.ZipFile` с поддержкой **ZIP64** (работает на базах > 2 ГБ и > 4 ГБ, где штатный `Compress-Archive` в PowerShell 5.1 падает).

> **Важно по кодировке `.ps1`:** в Windows PowerShell 5.1 скрипты с кириллицей обязаны быть сохранены в **UTF-8 with BOM** (в репозитории BOM уже выставлен). Не пересохраняйте `.ps1` в UTF-8 без BOM.

---

## 1. Развёртывание файлов и защита конфига

1. Создайте рабочий каталог на сервере и скопируйте файлы из `scripts/windows/`:

```powershell
New-Item -ItemType Directory -Path C:\Scripts\Backup-1C -Force | Out-Null
Copy-Item .\scripts\windows\Backup-1C.ps1, .\scripts\windows\Backup-1C.config.json.example, .\scripts\windows\setup-scheduled-task.ps1 C:\Scripts\Backup-1C\
Copy-Item C:\Scripts\Backup-1C\Backup-1C.config.json.example C:\Scripts\Backup-1C\Backup-1C.config.json
```

2. Ограничьте права на конфиг (в нём токен бота и пароли 1С — доступ только у `SYSTEM`, администраторов и сервисной учётки бекапа):

```powershell
icacls "C:\Scripts\Backup-1C\Backup-1C.config.json" /inheritance:r
icacls "C:\Scripts\Backup-1C\Backup-1C.config.json" /grant:r "SYSTEM:(F)" "Administrators:(F)"
```

*(если задача будет работать от отдельной учётки `SERVER\svc-1c-backup`, добавьте `"SERVER\svc-1c-backup:(R)"`).*

3. Добавьте каталог баз и каталог `BackupRoot` в исключения антивируса, чтобы проверка многогигабайтного `.dt` и `.zip` не замедляла выгрузку в разы.

---

## 2. Настройка Backup-1C.config.json

Откройте `C:\Scripts\Backup-1C\Backup-1C.config.json` (в путях JSON используйте двойной обратный слэш `\\`):

```json
{
  "BackupRoot": "D:\\Backup\\1C",
  "RetentionDays": 21,
  "MinFreeSpaceGB": 2,
  "OneCPath": "",

  "Safety": {
    "Stop1CSessions": true,
    "ForceKillAll1C": true,
    "Close1CAfterBackup": true,
    "UseVss": true,
    "AllowUnsafeCopy": false
  },

  "Telegram": {
    "BotToken": "<ТОКЕН_БОТА>",
    "ChatId": "<ID_ЧАТА>",
    "ThreadId": null,
    "Proxy": "socks5h://127.0.0.1:1080"
  },

  "Databases": [
    {
      "Name": "Бухгалтерия",
      "Type": "DT",
      "FilePath": "D:\\1C\\Accounting",
      "Compress": true,
      "OneCPath": "",
      "User": "Администратор",
      "Password": "",
      "UcCode": "",
      "DtTimeoutMinutes": 120
    }
  ]
}
```

| Параметр | Описание |
|---|---|
| `BackupRoot` | Локальный каталог для хранения архивов и папки `logs\` |
| `RetentionDays` | Срок хранения архивов в днях (по умолчанию `21`) |
| `MinFreeSpaceGB` | Минимальный остаток свободного места на диске `BackupRoot` перед стартом (по умолчанию `1` ГБ) |
| `OneCPath` | Путь к `1cv8.exe` (глобально или у конкретной базы). Пусто — автовыбор самой свежей 64-битной платформы |
| `Safety.Stop1CSessions` | `true` (по умолчанию) — принудительно закрывать открытые сеансы 1С |
| `Safety.ForceKillAll1C` | `true` (по умолчанию) — принудительно завершать все клиентские процессы 1С (`1cv8`, `1cv8c`, `1cv8s`, `1cestart`, `dbeng8`) во всех RDP-сессиях перед стартом и перед каждой базой |
| `Safety.Close1CAfterBackup` | `true` (по умолчанию) — принудительно закрывать клиентские процессы 1С после завершения бекапа, чтобы не оставались висеть до утра |
| `Databases[].FilePath` | Папка файловой базы, в которой лежит `1Cv8.1CD` |
| `Databases[].Compress` | `true` (по умолчанию) — сжимать `.dt` в `.dt.zip` и удалять исходный `.dt` |
| `Databases[].User` / `Password` | Пользователь 1С с правами «Администрирование» (если пароля нет — `""`) |
| `Databases[].UcCode` | Код разрешения доступа `/UC`, если на базе установлена блокировка соединений |
| `Databases[].DtTimeoutMinutes` | Лимит времени на выгрузку одной базы в минутах (по умолчанию `120`) |
| `Databases[].Enabled` | Необязательный флаг (`false` — временно пропустить базу без удаления из конфига) |

---

## 3. Настройка Telegram и прокси для РФ

В РФ `api.telegram.org` без прокси недоступен. Скрипт поддерживает оба типа прокси (применяется только к отправке отчёта в Telegram):

- **`socks5h://[user:pass@]host:port`** *(рекомендуется)* — отправляет через встроенный в Windows Server 2022 `C:\Windows\System32\curl.exe`; префикс `socks5h://` резолвит DNS на стороне прокси (не зависит от блокировок DNS провайдера);
- **`socks5://[user:pass@]host:port`** — SOCKS5 с локальным DNS через `curl.exe`;
- **`http://[user:pass@]host:port`** — HTTP-прокси через `Invoke-RestMethod` с автоматическим откатом на `curl.exe`.

Учётные данные прокси и пароль 1С маскируются (`***`) во всех логах и не передаются открытым текстом в командной строке `curl.exe`.

---

## 4. Предпроверка и контрольный запуск

Выполняйте из PowerShell от имени администратора:

```powershell
# 1. Проверка конфига, наличия 1Cv8.1CD, автовыбора 1cv8.exe и свободного места (без выгрузки)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\Backup-1C\Backup-1C.ps1" -DryRun

# 2. Проверка доставки уведомлений в Telegram через прокси
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\Backup-1C\Backup-1C.ps1" -TestTelegram

# 3. Боевой контрольный прогон (в нерабочее время, если Stop1CSessions=true)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\Backup-1C\Backup-1C.ps1"
```

Во время шага 3 убедитесь, что:
- на экране **не появилось** ни одного окна 1С;
- в `D:\Backup\1C\<База>\` создан архив `ГГГГ-ММ-ДД_ЧЧ-ММ-СС.dt.zip`;
- в Telegram пришёл сводный отчёт со статусом `✅`.

---

## 5. Автозапуск через Планировщик задач

Зарегистрируйте ежедневное задание:

```powershell
# Вариант А: от имени NT AUTHORITY\SYSTEM (если программная лицензия 1С компьютерная в C:\ProgramData\1C\licenses)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\Backup-1C\setup-scheduled-task.ps1" -Time "02:00"

# Вариант Б: от имени конкретной учётной записи (скрипт безопасно запросит пароль)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\Backup-1C\setup-scheduled-task.ps1" -Time "02:00" -RunAsUser "$env:COMPUTERNAME\Administrator"
```

Сразу проверьте запуск именно из контекста Планировщика (Session 0):

```powershell
Start-ScheduledTask -TaskName "Backup-1C"
Get-ScheduledTaskInfo -TaskName "Backup-1C"
Get-Content "D:\Backup\1C\logs\backup_$(Get-Date -Format 'yyyy-MM-dd').log" -Tail 40
```

---

## 6. Проверка результата и контрольное восстановление

Коды выхода `Backup-1C.ps1` (видны в истории Планировщика):
- `0` — все базы успешно выгружены и сжаты;
- `1` — ошибка хотя бы по одной базе или критический сбой;
- `2` — другой экземпляр скрипта уже выполняется (сработал межсессионный мьютекс `Global\Backup-1C-Prod`).

Логи на сервере:
- `BackupRoot\logs\backup_ГГГГ-ММ-ДД.log` — общий ход выполнения;
- `BackupRoot\logs\1c_<База>_<Метка>.log` — штатный вывод `/Out` самого Конфигуратора 1С по каждой базе.

**Контрольное восстановление (раз в месяц)** — распакуйте свежий `.dt.zip` и загрузите в пустую тестовую базу пакетно:

```powershell
"C:\Program Files\1cv8\8.3.xx.xxxx\bin\1cv8.exe" DESIGNER /F"D:\RestoreTest\IB" /RestoreIB"D:\RestoreTest\2026-12-02_02-00-00.dt" /Out"D:\RestoreTest\restore.log" -NoTruncate /DisableStartupDialogs /DisableStartupMessages
```

Для защиты от отказа диска вывозите каталог `BackupRoot` на отдельный NAS/сервер отдельной задачей (`robocopy D:\Backup\1C \\nas\1c-backups /MIR /R:2 /W:10`).

---

## 7. Частые ошибки

| Симптом | Причина | Решение |
|---|---|---|
| В отчёте Telegram: `Не обнаружена лицензия для использования программы` | Под `SYSTEM` не видна пользовательская лицензия или HASP-ключ | Перерегистрируйте задачу через `setup-scheduled-task.ps1 -RunAsUser ...` под учёткой, в которой открывается Конфигуратор |
| `Ошибка исключительной блокировки информационной базы` / `база заблокирована` | Ручной запуск без прав Администратора (UAC не даёт закрыть чужие RDP-сессии), веб-публикация (`w3wp.exe`/`httpd.exe`) или `Stop1CSessions: false` | Запускайте консоль **От имени администратора** (или через Планировщик с наивысшими правами); оставьте `Stop1CSessions: true` и `ForceKillAll1C: true` |
| `Ошибка аутентификации` в журнале 1С | Неверные `User` / `Password` или у пользователя нет полных прав администрирования ИБ | Проверьте вход под этими `User`/`Password` в Конфигуратор вручную |
| `Для работы с информационной базой требуется версия платформы не ниже ...` | База сконвертирована под более новую платформу, чем найдена | Установите нужную 64-битную платформу или явно укажите `OneCPath` |
| Вручную скрипт работает, а по расписанию ошибка `0x80070569` (`2147943785`) | У учётной записи `-RunAsUser` нет права «Вход в качестве пакетного задания» | `secpol.msc` → Локальные политики → Назначение прав пользователя → «Вход в качестве пакетного задания» |
| `-TestTelegram` не проходит через `socks5://` | Локальный DNS сервера не резолвит `api.telegram.org` или прокси недоступен | Замените схему на `socks5h://host:port` (резолв DNS через прокси) и проверьте доступность порта `Test-NetConnection host -Port port` |
| Кракозябры или синтаксическая ошибка при запуске `.ps1` | Файл пересохранили в UTF-8 **без BOM** | Сохраните `.ps1` в кодировке **UTF-8 with BOM** (`[System.Text.UTF8Encoding]::new($true)`) |
