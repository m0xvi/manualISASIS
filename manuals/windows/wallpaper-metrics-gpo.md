# Обои с метриками ПК через GPO: общий фон администратора + данные каждого компьютера поверх

Задача: всем доменным пользователям на всех ПК — обои, заданные админом, а поверх них блок с метриками **этого** компьютера (Boot Time, Host Name, список IP, Logon Domain, Logon Server, OS Version, User Name — как на типовом скриншоте). Статичная политика обоев метрики не умеет, BGInfo штампует свой вид. Здесь — готовое решение на PowerShell: один Logon-скрипт, полный контроль над картинкой, «свои» данные у каждого ПК.

Если подходит штамп Sysinternals (разные конфигурации для групп, экран входа) — см. [BGInfo через GPO](bginfo-gpo-wallpaper.md).

## Оглавление

- [0. Схема работы](#0-схема-работы)
- [1. Файлы](#1-файлы)
- [2. Поле в поле: что откуда берётся](#2-поле-в-поле-что-откуда-берётся)
- [3. Развёртывание на DC: пошагово](#3-развёртывание-на-dc-пошагово)
- [4. Обновление обоев и метрик](#4-обновление-обоев-и-метрик)
- [5. Проверка](#5-проверка)
- [6. Частые ошибки](#6-частые-ошибки)
- [7. Кастомизация](#7-кастомизация)
- [8. Альтернативы](#8-альтернативы)
- [9. Источники](#9-источники)

---

## 0. Схема работы

```
 base.jpg (SYSVOL)  ──┐
                      ├── Logon-скрипт ──> %LOCALAPPDATA%\Wallpaper\wallpaper-<ПК>.jpg ──> обои пользователя
 метрики ПК/сеанса  ──┘        (панель поверх base.jpg, SystemParametersInfo)
```

| Кто | Что делает |
|---|---|
| Администратор | кладёт `base.jpg` в SYSVOL. Заменил картинку → все ПК подтянут её при следующем входе |
| GPO (User Configuration → Logon) | запускает скрипт при входе **каждого** доменного пользователя |
| Скрипт | собирает метрики, рисует панель поверх `base.jpg`, ставит результат текущему пользователю |

Почему именно так:

- Политика `Desktop → Desktop Wallpaper` умеет только фиксированный файл — данных конкретного ПК в ней нет, и она **перетрёт** любой самостоятельный результат (причина 5 в [BGInfo-мануале](bginfo-gpo-wallpaper.md)). Поэтому фон задаётся файлом-подложкой, а не политикой.
- Путь к результату — **в профиле пользователя** (`%LOCALAPPDATA%\Wallpaper\`), а не общий `C:\...`: иначе два человека на одном ПК увидят «чужие» метрики (причина 1 в [BGInfo-мануале](bginfo-gpo-wallpaper.md)).
- Метрики — снимок на момент входа. Свежий IP после смены/VPN — перелогин или периодическая задача (раздел 4).
- Экран входа/блокировки скрипт не трогает — это отдельная задача (раздел 3, шаг 3 в [BGInfo-мануале](bginfo-gpo-wallpaper.md)).

---

## 1. Файлы

```
\\<домен>\SYSVOL\<домен>\
├── wallpaper\base.jpg              ← базовые обои администратора (права SYSVOL: читают все)
└── scripts\wallpaper-logon.ps1     ← скрипт из репозитория
```

- Скрипт: [`scripts/windows/wallpaper-logon.ps1`](../../scripts/windows/wallpaper-logon.ps1) (UTF-8 с BOM — иначе PowerShell 5.1 ломает кириллицу).
- Каталог `scripts\` SYSVOL одновременно виден как доля `NETLOGON`, поэтому скрипт можно вызывать и как `\\<домен>\NETLOGON\wallpaper-logon.ps1` — это один и тот же путь.
- Проверка доступности **с клиента**, до настройки GPO:

```bat
dir \\example.local\SYSVOL\example.local\wallpaper\base.jpg
dir \\example.local\NETLOGON\wallpaper-logon.ps1
```

Подставьте свой FQDN домена. Если SYSVOL недоступен в момент входа — скрипт не падает: рисует панель на чёрном фоне 1920×1080 и пишет ошибку в журнал.

---

## 2. Поле в поле: что откуда берётся

| Надпись на обоях | Источник |
|---|---|
| `Boot Time:` | `Win32_OperatingSystem.LastBootUpTime`, формат `dd.MM.yyyy HH:mm` |
| `Host Name:` | `%COMPUTERNAME%` |
| `IP Address:` | все IPv4 из `Get-NetIPAddress` (без `127.*` и `169.254.*`); каждый адрес — отдельной строкой в колонке значений |
| `Logon Domain:` | `%USERDOMAIN%` (NetBIOS-имя домена); при локальном входе к значению дописывается «(локальный вход)» |
| `Logon Server:` | `%LOGONSERVER%` без ведущих `\`; при локальном входе — имя компьютера |
| `OS Version:` | `ProductName` из `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion`; для Windows 11 апгрейд-фикс: сборка ≥ 22000 подменяет «Windows 10» на «Windows 11» |
| `User Name:` | `%USERNAME%` |

Отрисовка: `System.Drawing`, шрифт Segoe UI (14 px для 1080p — блок был уменьшен вдвое и слегка увеличен обратно, масштабируется по высоте `base.jpg`), полупрозрачная чёрная панель (альфа 160), метки — Bold, значения — Regular. Журнал скрипта: `%LOCALAPPDATA%\Wallpaper\last-run.log` (строки `OK …` и `ERROR …`).

---

## 3. Развёртывание на DC: пошагово

Сценарий: вход на контроллер домена учёткой **Domain Admin**, всё делаем на самом DC (GPMC входит в состав AD DS). Один GPO линкуется на корень домена — покрывает «всем пользователям и всем ПК». Loopback не нужен.

### 3.0. Чек-лист перед стартом

- [ ] Учётка **Domain Admin** (или делегированные права Read/Write/Manage GPO, если GPMC запускаете с рабочей станции).
- [ ] `base.jpg` подготовлен: разрешение экрана (1920×1080 / 2560×1440), JPG/PNG, до ~5 МБ.
- [ ] `wallpaper-logon.ps1` из репозитория скачан **как есть** (нужен UTF-8 с BOM) — не пересохранять через Блокнот.
- [ ] В домене нет включённой политики `Desktop Wallpaper` (проверим на шаге 3.3.C).

### 3.1. Файлы в SYSVOL

На DC: `Win+X` → **Windows PowerShell (администратор)**.

```powershell
$dom    = (Get-CimInstance Win32_ComputerSystem).Domain   # FQDN домена
$sysvol = "\\$dom\SYSVOL\$dom"

New-Item -ItemType Directory -Path "$sysvol\wallpaper" -Force   # каталог scripts\ уже существует
```

Скопируйте файлы (`.\` — папка, куда скачаны артефакты репозитория и ваш `base.jpg`):

```powershell
Copy-Item .\base.jpg            "$sysvol\wallpaper\base.jpg" -Force
Copy-Item .\wallpaper-logon.ps1 "$sysvol\scripts\wallpaper-logon.ps1" -Force

Get-Item "$sysvol\wallpaper\base.jpg", "$sysvol\scripts\wallpaper-logon.ps1" |
    Select-Object FullName, Length, LastWriteTime
```

Права на файлы должны наследоваться от SYSVOL (читают все доменные пользователи) — проверяем:

```powershell
icacls "$sysvol\wallpaper\base.jpg"
# в выводе нужна строка вида:  BUILTIN\Authenticated Users:(I)(R)
# (I) = право по наследованию — именно оно даёт чтение всем
```

Если у `Authenticated Users` нет `(R)`: `icacls "$sysvol\wallpaper" /reset /T` — вернуть наследование.

**Быстрый тест скрипта прямо на DC** (сменит обои и на самом DC — нормально, проверяем, что скрипт живой):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$sysvol\scripts\wallpaper-logon.ps1"
Get-Content "$env:LOCALAPPDATA\Wallpaper\last-run.log" -Tail 3
```

Ожидаем: последняя строка `OK  C:\Users\<вы>\AppData\Local\Wallpaper\wallpaper-<ИМЯ-ПК>.jpg`, на рабочем столе — панель с метриками этого сервера. Вместо `ERROR …` текст ошибки будет в той же строке журнала.

> **Несколько DC:** файл в SYSVOL реплицируется через DFSR (обычно до ~5 минут). Если проверяете сразу — убедитесь, что файл виден и с соседнего DC: `dir \\dc2\<FQDN>\SYSVOL\<FQDN>\wallpaper\base.jpg`.

### 3.2. Создание и линковка GPO

1. `Win+R` → `gpmc.msc` → Enter.
2. В дереве: **Forest → Domains → \<домен\> → Group Policy Objects** → правый клик → **New…** → имя `Wallpaper-Metrics` → OK.
3. Правый клик по **корню домена** → **Link an Existing GPO…** → `Wallpaper-Metrics` → OK.

Почему корень домена: в GPO обе секции — Computer Configuration («Always wait for the network», это компьютерные настройки) и User Configuration (логон-скрипт). Линк на корень применяет обе части ко всем пользователям и компьютерам. Если охват нужен не весь домен — линкуйте на OU пользователей, а Computer-часть либо оставьте отдельным доменным GPO (политика «Always wait» безвредна), либо продублируйте в GPO на OU компьютеров.

### 3.3. Настройка GPO

Правый клик `Wallpaper-Metrics` → **Edit…**.

**A. Computer Configuration** — `Policies → Administrative Templates → System → Logon`:

| Политика | Значение | Зачем |
|---|---|---|
| **Always wait for the network at computer startup and logon** | **Enabled** | логон-скрипт стартует после готовности сети — иначе на картинке пустой список IP |
| **Run logon scripts synchronously** (опционально) | **Enabled** | рабочий стол подождёт завершения скрипта; у нас это <1 секунды — если хотите «метрики уже на первом кадре» |

**B. User Configuration** — `Policies → Windows Settings → Scripts → Logon` → вкладка **Windows Scripts** → **Add…**:

- **Script Name:** `powershell.exe`
- **Script Parameters:**

```
-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "\\example.local\SYSVOL\example.local\scripts\wallpaper-logon.ps1"
```

FQDN подставьте свой (он же, что вычислился в `$dom` на шаге 3.1). Зачем `powershell.exe` + параметры, а не вкладка «PowerShell Scripts»: на вкладке нельзя передать `-ExecutionPolicy Bypass`, а политика `Restricted` в доменах — не редкость; без флага скрипт молча не выполнится.

**C. Проверка на конфликт.** В этом же GPO: `User Configuration → Administrative Templates → Desktop → Desktop` → политика **Desktop Wallpaper** = **Not Configured**. Затем на тестовом ПК `gpresult /r /scope user`: если в списке Applied Group Policy Objects есть другие GPO — откройте их и убедитесь, что `Desktop Wallpaper` / `Force a specific default wallpaper` нигде не **Enabled** (иначе они перетрут результат при каждом обновлении политики — причина 5 в [BGInfo-мануале](bginfo-gpo-wallpaper.md)). Закройте редактор.

### 3.4. Права на GPO

- **Scope → Security Filtering**: оставить `Authenticated Users` (Read + Apply) — это «применять всем». Нужен пилот на группе — см. раздел 5.2 [BGInfo-мануала](bginfo-gpo-wallpaper.md) и грабли MS16-072.
- **Delegation**: у `Authenticated Users` должно остаться право **Read** — лучше не трогать вовсе: без Read пользовательские политики (включая логон-скрипт) молча перестают применяться (MS16-072).

### 3.5. Тест на одном ПК

На тестовой доменной рабочей станции:

```bat
gpupdate /force
logoff
```

Войти снова и проверить:

```bat
reg query "HKCU\Control Panel\Desktop" /v WallPaper
dir "%LOCALAPPDATA%\Wallpaper"
type "%LOCALAPPDATA%\Wallpaper\last-run.log"
gpresult /r /scope user
```

Чек-лист теста:

- [ ] последняя строка `last-run.log` — `OK`;
- [ ] `WallPaper` указывает **в свой профиль** (`…\Users\<user>\AppData\Local\Wallpaper\wallpaper-<ПК>.jpg`), `WallpaperStyle` = `10`;
- [ ] на экране панель: `Host Name` = имя этого ПК, `IP Address` — все адреса этого ПК, `User Name` = вошедший пользователь;
- [ ] в `gpresult` GPO `Wallpaper-Metrics` в Applied Group Policy Objects;
- [ ] второй пользователь на том же ПК видит **своё** имя, но те же Host Name/IP (тест на «чужую картинку»).

### 3.6. Раскатка на остальные

- Линк на корень домена уже сделан: политика доедет до всех при следующем применении (по умолчанию ~90 минут + джиттер, плюс перезагрузка/вход). Принудительно на конкретном ПК: `gpupdate /force`.
- Массовая проверка с рабочей станции админа (WinRM/RPC должен открываться на клиентах):

```powershell
Invoke-Command -ComputerName PC01, PC02, SRV01 -ScriptBlock {
    Get-Content "$env:LOCALAPPDATA%\Wallpaper\last-run.log" -Tail 1 -ErrorAction SilentlyContinue
}
```

- Несколько DC: GPO реплицируется через AD-репликацию, файлы — через DFSR; на первых клиентах сверяйтесь с фактическим `gpresult`, а доступность файла — `dir \\<второй-DC>\SYSVOL\<FQDN>\wallpaper\base.jpg`.

### 3.7. Откат

1. `gpmc.msc` → правый клик по **линку** под доменом → **Delete Link** (или правый клик по GPO → **Disable** — вернуть можно включением).
2. Политикой в реестре ничего не задавалось (только логон-скрипт + одна админшаблонная политика внутри GPO) — «прилипших» значений после отката не остаётся. Старые картинки в `%LOCALAPPDATA%\Wallpaper` на клиентах безвредны; при желании удалите их GPP Files (Action = Delete).
3. После окончательного отката уберите из SYSVOL `wallpaper\base.jpg` и `scripts\wallpaper-logon.ps1`.

### 3.8. Чего не делать

- Не включать `Desktop Wallpaper` / `Force a specific default wallpaper` в других GPO параллельно (шаг 3.3.C).
- Не переносить запуск в `Computer Configuration → Startup`: скрипту нужен контекст пользователя (`%LOCALAPPDATA%`, `%USERNAME%`, `%LOGONSERVER%`) — от SYSTEM получите чужие пути и пустые поля сеанса.
- Не класть результат в общий путь (`C:\BGInfo\...`, сетевую папку) — «залипнет» у всех (причина 1 [BGInfo-мануала](bginfo-gpo-wallpaper.md)).
- Не пересохранять скрипт через Блокнот: кодировка обязана остаться UTF-8 с BOM.

### 3.9. Если GPO не применилась: диагностика

Признаки: в `gpresult /r /scope user` **нет** `Wallpaper-Metrics`, папки `%LOCALAPPDATA%\Wallpaper` на клиенте нет — скрипт не выполнялся вообще.

**1. Существует ли GPO и линкнута ли она** (на DC, PowerShell):

```powershell
Import-Module GroupPolicy
$g = Get-GPO -All | Where-Object DisplayName -like '*Wallpaper*'
$g | Format-List DisplayName, GpoStatus, CreationTime

# на каких контейнерах висит линк (пусто = нигде — самая частая причина):
$guid = "{$($g.Id)}"
Get-ADObject -Filter "gPLink -like '*$guid*'" -Properties gPLink |
    Select-Object DistinguishedName, gPLink
```

В GPMC то же самое: правый клик по домену/OU → **Show Linked Group Policy Objects**. **Создать GPO ≠ привязать**: объект в узле Group Policy Objects без линка никогда не применяется. Проверьте и то, что в самой GPO на вкладке Logon реально есть строка скрипта (GPO «пустая» для пользователя — в gpresult не попадёт).

**2. Причина на клиенте — один отчёт на всё:**

```bat
gpresult /h gpresult.html
```

В отчёте будут разделы применённых, **отфильтрованных** и **заблокированных** GPO прямо с причинами (Security Filtering, Block Inheritance, WMI-фильтр, «нет прав»). Ищите `Wallpaper-Metrics` именно там.

**3. Прочие частые причины:**

- **GPO видна в «Конфигурации компьютера», но отсутствует в «Конфигурации пользователя»** — самый показательный случай: либо секция User в GPO пуста (строку на вкладке Logon не добавили/не сохранили), либо на **OU пользователя** включён Block Inheritance: корневой линк до OU компьютеров доходит, а до OU пользователей — нет. Проверка: вкладка Logon в самой GPO + правый клик OU → Block Inheritance; в `gpresult /h` секция пользователя покажет причину. После исправления — `gpupdate /force` и **перелогин**: обновление политики логон-скрипт не выполняет.
- **Security Filtering / MS16-072**: в GPO → Delegation у `Authenticated Users` должно остаться право **Read** (раздел 5.2 [BGInfo-мануала](bginfo-gpo-wallpaper.md)); без Read пользовательские GPO молча не применяются.
- **Block Inheritance** на OU пользователя (правый клик OU → Block Inheritance): GPO, линкованная на домен, в такой OU не доедет — линкуйте прямо на OU или снимите блокировку.
- **Репликация**: GPO создали на одном DC, а клиент обработал политику с другого. Проверить и синхронизировать:

```powershell
repadmin /replsummary          # состояние репликации AD между DC
repadmin /syncall /AdeP        # принудительно синхронизировать AD со всеми
# SYSVOL (файлы) — отдельно, проверить на КАЖДОМ DC:
dir \\dc1\<FQDN>\SYSVOL\<FQDN>\scripts\wallpaper-logon.ps1
dir \\dc2\<FQDN>\SYSVOL\<FQDN>\scripts\wallpaper-logon.ps1
```

- **`gpupdate /force` + перелогин**: логон-скрипт выполняется только при входе в систему — обновление политики само его не запустит.

**4. «Групповая политика была применена с: DC…» в gpresult — это не ошибка и не привязка.**

Строка означает, какой DC выбрал **сам клиент** в этот раз для чтения настроек (DNS SRV-записи + Active Directory Sites + доступность). В настройках GPO «применять с такого-то DC» не существует; GPO реплицируется (AD + SYSVOL), поэтому после репликации политика одинакова с любого DC — «переключать политику на основной DC» нечего, достаточно дождаться/форсировать репликацию (команды выше) и тестировать заново.

Если клиенты стабильно уходят на «не тот» DC — это уже вопрос AD Sites and Services: подсети клиентов должны лежать в сайте нужного DC (иначе клиент берёт любой доступный). Проверка выбора:

```bat
nltest /dsgetdc:<FQDN домена> /force
```

**5. Чужой BGInfo перетирает обои.** Если

```bat
reg query "HKCU\Control Panel\Desktop" /v WallPaper
```

показывает `%TEMP%\BGInfo.bmp`, `C:\BGInfo\...` и т.п. — поверх результата работает сторонний BGInfo (путь в `%Temp%` — ровно ловушка из [BGInfo-мануала](bginfo-gpo-wallpaper.md): на мультипользовательских ПК он распадается на `Temp\1`, `Temp\2`). Найдите его источник запуска и отключите:

```bat
schtasks /query /fo LIST /v | findstr /i "bginfo"
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Run"
dir "%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup"
```

плюс `gpresult /h` — если BGInfo раздаётся GPP (Files/Scheduled Task/Startup), отключите элемент там (разделы 1–3 [BGInfo-мануала](bginfo-gpo-wallpaper.md)). Пока BGInfo запущен — он будет отбирать обои у нашего скрипта при каждом своём срабатывании.

---

## 4. Обновление обоев и метрик

| Что меняете | Что делать |
|---|---|
| Картинку-подложку | заменить `base.jpg` в SYSVOL → все ПК подтянут при следующем входе |
| Поля/стиль панели | править `wallpaper-logon.ps1` в SYSVOL → `gpupdate /force` + перелогин |
| Метрики без перелогина (сменился IP/VPN, поднялась вайфай-точка) | GPP Scheduled Task (схема раздела 3 [BGInfo-мануала](bginfo-gpo-wallpaper.md)): те же параметры команды, триггер «At log on» → **Repeat task every 15 minutes**, «Run only when user is logged on». Скрипт идемпотентен — повторные запуски безопасны |
| Принудительно у себя | выполнить команду из раздела 3.3 вручную в PowerShell |

---

## 5. Проверка

```bat
gpresult /r /scope user
reg query "HKCU\Control Panel\Desktop" /v WallPaper
reg query "HKCU\Control Panel\Desktop" /v WallpaperStyle
dir "%LOCALAPPDATA%\Wallpaper"
type "%LOCALAPPDATA%\Wallpaper\last-run.log"
```

Ожидания:

- в `WallPaper` — путь **в своём профиле** (`…\Users\<user>\AppData\Local\Wallpaper\wallpaper-<ПК>.jpg`), `WallpaperStyle` = `10` (Fill);
- в каталоге — свежий `wallpaper-<ПК>.jpg` и `last-run.log` со строкой `OK`;
- для отладки запустить команду из раздела 3.3 в **видимом** окне PowerShell (без `-WindowStyle Hidden`) — увидите вывод и ошибки сразу.

---

## 6. Частые ошибки

| Симптом | Причина | Решение |
|---|---|---|
| Чёрные обои, метрики на месте | `base.jpg` не найден: нет файла, опечатка в UNC, SYSVOL недоступен | `dir` UNC с клиента (раздел 1); скрипт молча подставляет чёрный фон — путь проверяется глазами |
| Обои не меняются вообще | GPO не отработала или ExecutionPolicy | `gpresult /r /scope user`; запуск команды вручную; `-ExecutionPolicy Bypass` в параметрах (раздел 3.3) |
| При сохранении: «В GDI+ возникла ошибка общего вида» (строка `Save`, в `last-run.log`) | каталог `%LOCALAPPDATA%\Wallpaper` ещё не создан — первая машина (логгер создавал его только после сохранения); либо файл прошлого запуска заблокирован/read-only | фикс скрипта от 16.12.2026: каталог создаётся **до** Save, старый файл удаляется, при падении кодека — повтор без `EncoderParameters`, в лог пишется `[файл: …]`; вручную: `New-Item -ItemType Directory -Path "$env:LOCALAPPDATA\Wallpaper" -Force` и повторить запуск |
| В `gpresult` нет `Wallpaper-Metrics`, папки `%LOCALAPPDATA%\Wallpaper` нет — скрипт не выполнялся | GPO создана, но не линкована / отфильтрована (Security Filtering, Block Inheritance) / не реплицировалась к DC, с которого читал клиент | раздел 3.9: `Get-GPO` + запрос `gPLink`, `gpresult /h`, `repadmin /syncall /AdeP` |
| Обои перетирает другой штамп: `WallPaper` = `%TEMP%\BGInfo.bmp` и т.п. | на ПК работает сторонний BGInfo (путь в `%Temp%` — ловушка BGInfo-мануала) | раздел 3.9, п.5: найти источник запуска BGInfo и отключить |
| `gpresult`: «Групповая политика была применена с: \<другой DC\>» | это DC, выбранный клиентом в этот раз (DNS/Sites/доступность), а не привязка GPO к серверу | не ошибка: после репликации политика одинакова с любого DC — раздел 3.9, п.4 |
| Файл новый, а на экране старая картинка | кэш `TranscodedWallpaper` / `CachedFiles` | скрипт чистит кэш сам при каждом запуске; если мешает стороннее ПО — logoff-скрипт `clear-wallpaper-cache.cmd` из [BGInfo-мануала](bginfo-gpo-wallpaper.md), раздел 4 |
| Вместо списка IP пусто или мусор | сеть ещё не поднялась | «Always wait for the network at computer startup and logon» (раздел 3.3.A) |
| «Залипает» метрика другого пользователя | общий путь к результату | оставьте `%LOCALAPPDATA%` в скрипте — так и задумано |
| Панель налезает на панель задач / мелкая на 4K | `base.jpg` не в разрешении экрана | base.jpg в разрешении экрана (1920×1080 / 2560×1440); скрипт масштабирует панель по высоте картинки, но глазами проверить стоит |
| Результат дерётся с политикой обоев | включена `Desktop Wallpaper` | выключить (раздел 3.3.C) |
| Квадратики вместо букв | старая ОС без Segoe UI | в двух строках скрипта заменить `'Segoe UI'` на `'Tahoma'` или `'Arial'` |
| Пустые `Logon Domain`/`Logon Server` | вход локальной учёткой | норма: поле помечено «(локальный вход)» |
| Нужны данные на экране входа | скрипт работает только в сеансе пользователя | отдельная компьютерная задача от SYSTEM с `logon.bgi` — раздел 3, шаг 3 [BGInfo-мануала](bginfo-gpo-wallpaper.md) |

---

## 7. Кастомизация

Всё в начале блока рендера скрипта:

- **Состав и порядок полей** — массив `$rows`; `Values` у поля может быть массивом (так сделан многострочный `IP Address`). Добавить, например, MAC или версию домена — одна строка в массиве + данные из WMI/AD.
- **Шрифт, прозрачность панели, отступы** — `$fontSize`, `FromArgb(160, 0, 0, 0)`, `$padX/$padY/$colGap/$lineH/$rowGap`; значения заданы под 1080p и масштабируются по высоте `base.jpg` (`$scale`). Константы сейчас вдвое меньше исходных с лёгкой подстройкой вверх (шрифт 14 px, `lineH` 22 — исходно было 22/34) — чтобы менять масштаб блока, правьте их пропорционально.
- **Положение панели** — блок «Позиция панели» в скрипте: левый нижний угол экрана — левый край панели на 10% ширины от левого края (правее столбца рабочих иконок), нижний край панели — 7% от низа. Координаты считаются в экранных пространстве и переводятся в координаты `base.jpg` по правилу Fill (масштаб + центральная обрезка), поэтому место одинаково при любом разрешении картинки и экрана; правятся числа `0.10` и `0.07`. При нескольких мониторах панель встаёт на основной — проверить на двухмониторной машине.
- **Стиль обоев** — `WallpaperStyle` = `10` (Fill); другие режимы: `6` Fit, `8` Stretch, `2` Center.

---

## 8. Альтернативы

| Инструмент | Когда брать |
|---|---|
| **Этот скрипт** (PowerShell + System.Drawing) | нужен именно вид «панель как на скриншоте поверх корпоративных обоев», свой состав полей и полный контроль |
| [BGInfo через GPO](bginfo-gpo-wallpaper.md) | готовый штамп Sysinternals без кода: поля из коробки, разные `.bgi` для групп, экран входа; вид — «свой» BGInfo |
| [Аналоги из раздела 8 BGInfo-мануала](bginfo-gpo-wallpaper.md#8-аналоги-чем-заменить-bginfo) | живые метрики без изменения обоев → Desktop Info; «красиво» и готовы сопровождать скины → Rainmeter |

---

## 9. Источники

- Microsoft Learn, `SystemParametersInfo` / `SPI_SETDESKWALLPAPER` — применение пути к обоям из приложения.
- Кэш обоев Windows (`%APPDATA%\Microsoft\Windows\Themes\TranscodedWallpaper`, `CachedFiles`) и правило «перечитывать источник только при смене пути» — разбор и источники в [BGInfo-мануале](bginfo-gpo-wallpaper.md), разделы 4 и 9.
- Требование «Always wait for the network at computer startup and logon» для корректного IP в логон-скриптах — практика развёртываний BGInfo/логон-скриптов (раздел 3 [BGInfo-мануала](bginfo-gpo-wallpaper.md)).
- `Win32_OperatingSystem`, `Get-NetIPAddress`, `%LOGONSERVER%`/`%USERDOMAIN%` — Microsoft Learn, WMI и переменные среды Windows.

---

*Проверено по документации и типовым развёртываниям: декабрь 2026.*
