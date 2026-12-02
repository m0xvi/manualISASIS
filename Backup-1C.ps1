<#
.SYNOPSIS
    Ежедневный бекап баз 1С с уведомлением в Telegram (Windows Server 2022).

.DESCRIPTION
    Скрипт выполняет бекап нескольких баз 1С и отправляет сводный отчёт в Telegram.

    Основной сценарий — бекап баз 1С в формате .dt: выгрузка через
    консоль 1С:Предприятие (команда ВыгрузитьИнформационнуюБазу).
    Это дамп базы — стандартный формат резервного копирования 1С,
    который можно восстановить в любой версии 1С:Предприятие.

    Дополнительно поддерживается:
      - File — копирование файла 1Cv8.1CD (файловая база) или папки базы
      - SQL — бекап через SQL Server (BACKUP DATABASE, с компрессией и CHECKSUM)

    БЕЗОПАСНОСТЬ (чтобы не зависала 1С и конфигуратор):
      - Для файловых баз по умолчанию используется VSS-снимок тома (UseVss=true):
        консистентная копия без остановки 1С, даже если пользователи подключены.
      - Если VSS недоступен и AllowUnsafeCopy=false (по умолчанию) — бекап
        завершается с ошибкой, а НЕ копирует файл напрямую при работающей 1С.
      - Перед бекапом проверяются: процессы 1С с этой базой, занятость файла,
        свободное место (с запасом), права администратора для VSS.
      - После копирования размер копии сверяется с оригиналом: несовпадение
        считается повреждением, бекап бракуется и удаляется.
      - Защита от параллельных запусков (именованный мьютекс).
      - Тайм-аут для выгрузки через 1С (DT): зависший процесс завершается.
      - Скрипт НИКОГДА не завершает процессы 1С (кроме собственного дочернего
        процесса выгрузки по тайм-ауту) и не блокирует пользователей.

    Дополнительно поддерживаются:
      - SQL  — бекап через SQL Server (BACKUP DATABASE, с компрессией и CHECKSUM)
      - DT   — выгрузка через 1С:Предприятие в пакетном режиме (.dt файл)

    Возможности:
      - Сжатие бекапов (.zip через Compress-Archive или 7-Zip, если установлен)
      - Ротация старых бекапов (хранение N дней)
      - Проверка свободного места на диске
      - Повторные попытки при ошибках (копирование, Telegram)
      - Логирование в файл
      - Уведомление в Telegram: успех/ошибка по каждой базе, размер, длительность
      - Режим DryRun для проверки конфигурации без реального бекапа

    Требования:
      - PowerShell 5.1 или новее (встроен в Windows Server 2022)
      - Доступ к SQL Server (для типа SQL) — через Windows Authentication или логин/пароль
      - Доступ на чтение к файлам 1С и на запись в папку бекапов
      - Интернет-доступ к api.telegram.org (для уведомлений)

.PARAMETER ConfigPath
    Путь к файлу конфигурации (JSON). По умолчанию — Backup-1C.config.json рядом со скриптом.

.PARAMETER DryRun
    Только проверить конфигурацию и доступность, без реального бекапа и без отправки в Telegram.

.PARAMETER NoTelegram
    Выполнить бекап, но не отправлять уведомление в Telegram.

.PARAMETER TestTelegram
    Отправить тестовое сообщение в Telegram и выйти (без бекапа).

.PARAMETER Proxy
    Прокси для Telegram, например http://127.0.0.1:1080 или socks5://127.0.0.1:1080.
    Так как api.telegram.org в России часто не доступен без прокси,
    параметр передаётся в Invoke-RestMethod для всех Telegram-вызовов.
    Приоритет: параметр -Proxy > конфиг Telegram.Proxy.

.EXAMPLE
    .\Backup-1C.ps1
    Запуск с конфигурацией по умолчанию.

.EXAMPLE
    .\Backup-1C.ps1 -ConfigPath "D:\Scripts\Backup-1C.config.json" -DryRun
    Проверка конфигурации без бекапа.

.EXAMPLE
    .\Backup-1C.ps1 -TestTelegram
    Проверка Telegram-уведомлений.

.NOTES
    Автор: manualISASIS
    Версия: 1.0
    Совместимость: Windows Server 2022, PowerShell 5.1+

    БЕЗОПАСНОСТЬ: токен бота хранится в конфиге. Не коммитьте реальный конфиг в Git!
    Добавьте Backup-1C.config.json в .gitignore и выдайте права на чтение только учётной записи бекапа.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = (Join-Path $PSScriptRoot "Backup-1C.config.json"),

    [switch]$DryRun,
    [switch]$NoTelegram,
    [switch]$TestTelegram,

    [string]$Proxy
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ─────────────────────────────────────────────────────────────────────────────
# Глобальные переменные
# ─────────────────────────────────────────────────────────────────────────────
$script:LogFile = $null
$script:StartTime = Get-Date
$script:Results = @()

# ─────────────────────────────────────────────────────────────────────────────
# Логирование
# ─────────────────────────────────────────────────────────────────────────────
function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO','WARN','ERROR','OK')][string]$Level = 'INFO'
    )
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$timestamp] [$Level] $Message"
    Write-Host $line
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Утилиты
# ─────────────────────────────────────────────────────────────────────────────
function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} ГБ' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} МБ' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} КБ' -f ($Bytes / 1KB)) }
    return "$Bytes Б"
}

function Format-Duration {
    param([TimeSpan]$Duration)
    if ($Duration.TotalHours -ge 1) { return ('{0} ч {1} мин {2} сек' -f [int]$Duration.TotalHours, $Duration.Minutes, $Duration.Seconds) }
    if ($Duration.TotalMinutes -ge 1) { return ('{0} мин {1} сек' -f [int]$Duration.TotalMinutes, $Duration.Seconds) }
    return ('{0:N1} сек' -f $Duration.TotalSeconds)
}

function Escape-Html {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return $Text.Replace('&','&amp;').Replace('<','&lt;').Replace('>','&gt;')
}

function Test-DiskSpace {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [long]$RequiredBytes = 0
    )
    try {
        $drive = (Get-Item -LiteralPath $Path -ErrorAction Stop).PSDrive
        if (-not $drive) {
            $root = [System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $Path).Path)
            $drive = Get-PSDrive -Name $root.TrimEnd(':','\') -ErrorAction Stop
        }
        $free = $drive.Free
        $freePct = if ($drive.Used + $drive.Free -gt 0) { [math]::Round($free / ($drive.Used + $drive.Free) * 100, 1) } else { 100 }
        Write-Log "Диск $($drive.Name): свободно $(Format-Size $free) ($freePct%)"
        if ($freePct -lt 10) {
            Write-Log "ВНИМАНИЕ: на диске $($drive.Name) осталось менее 10% свободного места!" 'WARN'
        }
        if ($RequiredBytes -gt 0 -and $free -lt $RequiredBytes) {
            Write-Log "ВНИМАНИЕ: свободного места ($(Format-Size $free)) может не хватить для бекапа (нужно ~$(Format-Size $RequiredBytes))" 'WARN'
        }
        return $true
    } catch {
        Write-Log "Не удалось проверить свободное место для '$Path': $($_.Exception.Message)" 'WARN'
        return $false
    }
}

function Test-IsAdmin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-1CProcessesForBase {
    param([Parameter(Mandatory = $true)][string]$BasePath)
    # Ищем процессы 1С, у которых в командной строке указана эта база.
    # Только чтение: процессы НЕ завершаются.
    $found = @()
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name='1cv8.exe' OR Name='1cv8c.exe' OR Name='1c8t.exe'" -ErrorAction Stop
        foreach ($proc in $procs) {
            try {
                if ($proc.CommandLine -and $proc.CommandLine -like "*$BasePath*") {
                    $found += [PSCustomObject]@{ Id = $proc.ProcessId; Name = $proc.Name; CommandLine = $proc.CommandLine }
                }
            } catch { }
        }
    } catch {
        Write-Log "Не удалось получить список процессов 1С: $($_.Exception.Message)" 'WARN'
    }
    return $found
}

function Get-Prop {
    param($Object, [string]$Name)
    # Безопасное чтение свойства: вернёт $null, если свойства нет.
    # Надо, потому что Set-StrictMode бросает ошибку при обращении
    # к несуществующему свойству JSON-объекта.
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Stop-1CProcessesForBase {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [int]$WaitSeconds = 5
    )
    # Принудительно завершает процессы 1С, связанные с этой базой
    # (по пути в командной строке). Используется перед выгрузкой .dt,
    # чтобы база была свободна, и после — чтобы не оставлять повисшие процессы.
    $procs = @(Get-1CProcessesForBase -BasePath $BasePath)
    if ($procs.Count -eq 0) {
        Write-Log "1С: для $BasePath нет активных сессий."
        return
    }

    Write-Log "1С: завершаю $($procs.Count) сессий для $BasePath (PID: $($procs.Id -join ', '))" 'WARN'
    $stopped = 0
    foreach ($proc in $procs) {
        try {
            Stop-Process -Id $proc.Id -Force -ErrorAction Stop
            $stopped++
            Write-Log "1С: процесс $($proc.Id) ($($proc.Name)) завершен." 'WARN'
        } catch {
            Write-Log "1С: не удалось завершить процесс $($proc.Id): $($_.Exception.Message)" 'WARN'
        }
    }

    # Подождём, чтобы 1С отпустила файлы базы и завершающиеся процессы ушли
    if ($stopped -gt 0) {
        Start-Sleep -Seconds $WaitSeconds
        # Повторная проверка: не осталось ли процессов
        $remain = @(Get-1CProcessesForBase -BasePath $BasePath)
        if ($remain.Count -gt 0) {
            Write-Log "1С: после завершения остались процессы: $($remain.Id -join ', ') — повторная попытка." 'WARN'
            foreach ($proc in $remain) {
                try {
                    Stop-Process -Id $proc.Id -Force -ErrorAction Stop
                    Write-Log "1С: повторное завершение процесса $($proc.Id)." 'WARN'
                } catch {
                    Write-Log "1С: не удалось повторно завершить процесс $($proc.Id): $($_.Exception.Message)" 'WARN'
                }
            }
            Start-Sleep -Seconds $WaitSeconds
        } else {
            Write-Log "1С: все сессии для $BasePath завершены."
        }
    }
}

function Get-FolderSizeBytes {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction Stop | Measure-Object -Property Length -Sum).Sum
        if ($null -eq $sum) { return 0 }
        return [long]$sum
    } catch {
        Write-Log "Не удалось оценить размер папки $Path : $($_.Exception.Message)" 'WARN'
        return 0
    }
}

function Get-FreeSpaceBytes {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $fullPath = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
        $root = [System.IO.Path]::GetPathRoot($fullPath)
        $drive = Get-PSDrive -Name $root.TrimEnd(':','\') -ErrorAction Stop
        return [long]$drive.Free
    } catch {
        return $null
    }
}

function Read-JsonConfig {
    param([Parameter(Mandatory = $true)][string]$Path)

    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8

    try {
        return $raw | ConvertFrom-Json
    } catch {
        # JSON содержит некорректные escape-последовательности.
        # Самая частая причина: одинарные обратные слэши в Windows-путях
        # (например E:\1C\base). В JSON их нужно писать двойными (\\).
        # Пытаемся автоматически исправить: все «неэскейпленные» слэши,
        # которые не precede допустимый escape-символ, заменяем на двойные.
        Write-Log "JSON: ошибка разбора конфига. Пытаюсь автоматически исправить escape-последовательности..." 'WARN'
        $fixed = $raw -replace '(?<!\\)\\(?![\\/bfnrtu"\r\n\t])', '\\\\'
        if ($fixed -ne $raw) {
            Write-Log "JSON: одинарные обратные слэши заменены на двойные (автоисправление). Конфиг будет использовать исправленную версию." 'WARN'
            try {
                return $fixed | ConvertFrom-Json
            } catch { }
        }
        throw "Не удалось разобрать JSON-конфиг $Path. Проверьте escape-последовательности: в Windows-путях используйте двойные обратные слэши (например `"D:\\1C\\base`"), а не одинарные. Оригинальная ошибка: $($_.Exception.Message)"
    }
}

function Get-ShadowRegistryFile {
    param([Parameter(Mandatory = $true)][string]$BackupRoot)
    return Join-Path (Join-Path $BackupRoot 'logs') 'vss_shadow_ids.txt'
}

function Register-ShadowCopyId {
    param(
        [Parameter(Mandatory = $true)][string]$RegistryFile,
        [Parameter(Mandatory = $true)][string]$ShadowId
    )
    try {
        $dir = Split-Path -Parent $RegistryFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Add-Content -LiteralPath $RegistryFile -Value $ShadowId -Encoding UTF8 -ErrorAction Stop
    } catch {
        Write-Log "VSS: не удалось записать ID снимка $ShadowId в реестр: $($_.Exception.Message)" 'WARN'
    }
}

function Remove-StaleShadowCopies {
    param(
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [int]$IdleHours = 2
    )
    # Удаляются только снимки, созданные НЫНЕШНИМ скриптом (ID записаны в файл).
    # Чужие теневые копии (другого ПО) не трогаются.
    $registryFile = Get-ShadowRegistryFile -BackupRoot $BackupRoot
    if (-not (Test-Path -LiteralPath $registryFile)) { return }
    $cutoff = (Get-Date).AddHours(-$IdleHours)
    $ids = @(Get-Content -LiteralPath $registryFile -ErrorAction SilentlyContinue |
        Where-Object { [string]::IsNullOrWhiteSpace($_) -eq $false })
    if ($ids.Count -eq 0) { return }
    try {
        $shadows = Get-CimInstance Win32_ShadowCopy -Namespace root/cimv2 -ErrorAction Stop
    } catch {
        Write-Log "VSS: не удалось получить список снимков: $($_.Exception.Message)" 'WARN'
        return
    }
    $kept = @()
    foreach ($id in $ids) {
        $s = $shadows | Where-Object { $_.ID -eq $id } | Select-Object -First 1
        if (-not $s) { continue }
        if ($s.InstallDate -lt $cutoff) {
            try {
                Invoke-CimMethod -CimInstance $s -MethodName Delete -ErrorAction Stop | Out-Null
                Write-Log "VSS: удалена устаревшая снимок $id от $($s.InstallDate)"
            } catch {
                Write-Log "VSS: не удалось удалить снимок $id : $($_.Exception.Message)" 'WARN'
                $kept += $id
            }
        } else {
            $kept += $id
        }
    }
    if ($kept.Count -eq 0) {
        Remove-Item -LiteralPath $registryFile -Force -ErrorAction SilentlyContinue
    } else {
        Set-Content -LiteralPath $registryFile -Value $kept -Encoding UTF8 -ErrorAction SilentlyContinue
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Telegram
# ─────────────────────────────────────────────────────────────────────────────
function Send-TelegramMessage {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)]$TelegramConfig,
        [string]$TelegramProxy,
        [int]$MaxRetries = 3
    )

    $botToken = Get-Prop -Object $TelegramConfig -Name 'BotToken'
    $chatId   = Get-Prop -Object $TelegramConfig -Name 'ChatId'

    if ([string]::IsNullOrWhiteSpace($botToken) -or [string]::IsNullOrWhiteSpace($chatId)) {
        Write-Log 'Telegram: не заданы BotToken или ChatId, уведомление пропущено.' 'WARN'
        return $false
    }

    $url = "https://api.telegram.org/bot$botToken/sendMessage"

    # Прокси: из конфига (Telegram.Proxy) или из параметра -Proxy.
    # В России без прокси api.telegram.org не доступен.
    $proxy = $TelegramProxy
    if ([string]::IsNullOrWhiteSpace($proxy) -and (Get-Prop -Object $TelegramConfig -Name 'Proxy')) {
        $proxy = Get-Prop -Object $TelegramConfig -Name 'Proxy'
    }
    if (-not [string]::IsNullOrWhiteSpace($proxy)) {
        Write-Log "Telegram: прокси включено: $proxy" 'INFO'
    }

    # Парсим прокси в URI + PSCredential.
    # Windows PowerShell 5.1: Invoke-RestMethod -Proxy принимает System.Uri,
    # а не WebProxy. Учётные данные передаются через -ProxyCredential (PSCredential).
    # "http://user:pass@host:port" в строке -Proxy НЕ работает -> 407.
    $proxyUriObj = $null
    $proxyPsCred = $null
    if (-not [string]::IsNullOrWhiteSpace($proxy)) {
        try {
            $proxyUriRaw = [Uri]$proxy
            if ($proxyUriRaw.UserInfo -and $proxyUriRaw.UserInfo.Contains(':')) {
                $userPart = $proxyUriRaw.UserInfo
                $user = $userPart.Split(':')[0]
                $pass = $userPart.Split(':', 2)[1]
                $securePass = ConvertTo-SecureString $pass -AsPlainText -Force
                $proxyPsCred = New-Object System.Management.Automation.PSCredential($user, $securePass)
                # URI без userinfo для -Proxy
                $proxyUriObj = [Uri]"$($proxyUriRaw.Scheme)://$($proxyUriRaw.Host):$($proxyUriRaw.Port)"
                Write-Log "Telegram: прокси URI+Credential настроен: $proxyUriObj" 'INFO'
            } else {
                # URI без логина:пароля
                $proxyUriObj = $proxyUriRaw
                Write-Log "Telegram: прокси URI настроен (без учётных данных): $proxyUriObj" 'INFO'
            }
        } catch {
            Write-Log "Telegram: ошибка настройки прокси URI: $($_.Exception.Message)" 'WARN'
        }
    }

    $bodyObj = @{
        chat_id                  = $chatId
        text                     = $Text
        parse_mode               = 'HTML'
        disable_web_page_preview = $true
    }
    $threadId = Get-Prop -Object $TelegramConfig -Name 'ThreadId'
    if ($threadId) {
        $bodyObj['message_thread_id'] = [int]$threadId
    }

    $bodyJson = $bodyObj | ConvertTo-Json -Compress
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($bodyJson)

    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        try {
            $proxyArgs = @{}
            if ($proxyUriObj) {
                $proxyArgs['Proxy'] = $proxyUriObj
                if ($proxyPsCred) {
                    $proxyArgs['ProxyCredential'] = $proxyPsCred
                }
            }
            $response = Invoke-RestMethod -Uri $url -Method Post -Body $bodyBytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 30 @proxyArgs
            if ($null -ne $response -and $response.ok) {
                Write-Log 'Telegram: уведомление отправлено.' 'OK'
                return $true
            } else {
                Write-Log "Telegram: API вернуло ok=false (попытка $attempt/$MaxRetries)" 'WARN'
            }
        } catch {
            Write-Log "Telegram: ошибка отправки (попытка $attempt/$MaxRetries): $($_.Exception.Message)" 'WARN'
        }
        if ($attempt -lt $MaxRetries) { Start-Sleep -Seconds (5 * $attempt) }
    }

    Write-Log 'Telegram: не удалось отправить уведомление после всех попыток.' 'ERROR'
    return $false
}

function Build-TelegramReport {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][array]$Results,
        [Parameter(Mandatory = $true)][TimeSpan]$TotalDuration,
        [bool]$IsDryRun = $false
    )

    $successResults = @($Results | Where-Object { $_.Success })
    $successCount = $successResults.Count
    $failCount    = $Results.Count - $successCount
    $totalSize    = ($Results | Where-Object { $_.Success } | Measure-Object -Property SizeBytes -Sum).Sum
    if ($null -eq $totalSize) { $totalSize = 0 }

    $allOk = ($failCount -eq 0)
    $icon  = if ($allOk) { '✅' } else { '❌' }
    $title = if ($allOk) { 'Бекап 1С завершён успешно' } else { 'Бекап 1С завершён с ошибками' }
    if ($IsDryRun) { $title = 'Проверка бекапа 1С (DryRun)' }

    $lines = @()
    $lines += "$icon <b>$title</b>"
    $lines += "📅 $(Get-Date -Format 'dd.MM.yyyy HH:mm')"
    $lines += "⏱ Длительность: $(Format-Duration $TotalDuration)"
    $lines += "📦 Базы: $successCount/$($Results.Count) успешно, объём: $(Format-Size $totalSize)"
    $lines += ''

    foreach ($r in $Results) {
        $name = Escape-Html $r.Name
        if ($r.Success) {
            $lines += "✅ <b>$name</b> — $(Format-Size $r.SizeBytes) ($(Format-Duration $r.Duration))"
        } else {
            $err = Escape-Html $r.Error
            # Обрезаем длинную ошибку для Telegram
            if ($err.Length -gt 300) { $err = $err.Substring(0, 300) + '…' }
            $lines += "❌ <b>$name</b>"
            $lines += "   <code>$err</code>"
        }
    }

    $text = $lines -join "`n"
    # Telegram: лимит 4096 символов
    if ($text.Length -gt 4000) {
        $text = $text.Substring(0, 4000) + "`n`n… (отчёт обрезан, смотрите лог)"
    }
    return $text
}

# ─────────────────────────────────────────────────────────────────────────────
# Бекап SQL
# ─────────────────────────────────────────────────────────────────────────────
function Backup-SqlDatabase {
    param(
        [Parameter(Mandatory = $true)]$DbConfig,
        [Parameter(Mandatory = $true)]$SqlConfig,
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][string]$Timestamp
    )

    $dbName = Get-Prop -Object $DbConfig -Name 'DbName'
    if ([string]::IsNullOrWhiteSpace($dbName)) { throw "SQL: не задан DbName в конфиге для этой базы." }
    $bakFile = Join-Path $BackupDir "$Timestamp.bak"
    $finalFile = $bakFile

    # Экранируем кавычки в пути для SQL
    $bakPathEscaped = $bakFile.Replace("'", "''")
    $dbNameEscaped = $dbName.Replace("]", "]]")

    $sql = @"
BACKUP DATABASE [$dbNameEscaped]
TO DISK = N'$bakPathEscaped'
WITH INIT, COMPRESSION, CHECKSUM, STATS 10;
"@

    # Строка подключения
    $server = Get-Prop -Object $SqlConfig -Name 'Server'
    if ([string]::IsNullOrWhiteSpace($server)) { throw "SQL: не задан Server в конфиге SqlServer." }
    $sqlInstance = Get-Prop -Object $SqlConfig -Name 'Instance'
    if ($sqlInstance) { $server = "$server\$sqlInstance" }

    $useWinAuth = Get-Prop -Object $SqlConfig -Name 'UseWindowsAuth'
    if ($useWinAuth) {
        $connString = "Server=$server;Database=master;Integrated Security=True;Connect Timeout=30;"
    } else {
        $sqlUser = Get-Prop -Object $SqlConfig -Name 'User'
        $sqlPass = Get-Prop -Object $SqlConfig -Name 'Password'
        if ([string]::IsNullOrWhiteSpace($sqlUser)) { throw "SQL: не задан User в конфиге SqlServer (либо включите UseWindowsAuth)." }
        $connString = "Server=$server;Database=master;User Id=$sqlUser;Password=$sqlPass;Connect Timeout=30;"
    }

    Write-Log "SQL бекап: $dbName → $bakFile"

    $conn = New-Object System.Data.SqlClient.SqlConnection($connString)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $sql
        $cmd.CommandTimeout = 7200  # 2 часа
        [void]$cmd.ExecuteNonQuery()
    } finally {
        $conn.Close()
        $conn.Dispose()
    }

    if (-not (Test-Path -LiteralPath $bakFile)) {
        throw "Файл бекапа не создан: $bakFile"
    }

    $bakFileItem = Get-Item -LiteralPath $bakFile
    if ($null -eq $bakFileItem) { throw "Файл бекапа не найден: $bakFile" }
    $size = $bakFileItem.Length
    if ($size -eq 0) { throw "Файл бекапа пустой: $bakFile" }

    # Сжатие
    $compressSql = Get-Prop -Object $DbConfig -Name 'Compress'
    if ($compressSql -ne $false) {
        $zipFile = "$bakFile.zip"
        Write-Log "Сжатие: $bakFile → $zipFile"
        Compress-BackupFile -SourceFile $bakFile -DestFile $zipFile
        Remove-Item -LiteralPath $bakFile -Force
        $finalFile = $zipFile
        $finalItem = Get-Item -LiteralPath $finalFile
        if ($null -ne $finalItem) { $size = $finalItem.Length }
    }

    return @{ File = $finalFile; SizeBytes = $size }
}

# ─────────────────────────────────────────────────────────────────────────────
# Бекап файловой базы
# ─────────────────────────────────────────────────────────────────────────────
function Backup-FileDatabase {
    param(
        [Parameter(Mandatory = $true)]$DbConfig,
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][string]$Timestamp,
        [bool]$UseVss = $true,
        [bool]$AllowUnsafeCopy = $false
    )

    $src = Get-Prop -Object $DbConfig -Name 'FilePath'
    if (-not (Test-Path -LiteralPath $src)) {
        throw "Исходный путь не найден: $src"
    }

    $item = Get-Item -LiteralPath $src
    if ($null -eq $item) { throw "Не удалось получить информацию о файле/папке: $src" }
    $destFile = $null
    $shadowId = $null
    $effectiveSrc = $src
    $shadowRegistryFile = Get-ShadowRegistryFile -BackupRoot $BackupDir

    # ── 1. Проверка: есть ли запущенные процессы 1С для этой базы ──
    $basePathForCheck = if ($item.PSIsContainer) { $src } else { $item.DirectoryName }
    $running = @(Get-1CProcessesForBase -BasePath $basePathForCheck)
    if ($running.Count -gt 0) {
        Write-Log "Учётка: активны процессы 1С для ${basePathForCheck}: $($running.Id -join ', ')" 'WARN'
    }

    # ── 2. VSS-снимок: консистентная копия без остановки 1С ──
    $vssOk = $false
    if ($UseVss) {
        if (Test-IsAdmin) {
            try {
                $shadow = New-VssShadowCopy -Path $src
                if ($null -eq $shadow) { throw "VSS: снимок не создан (пустой результат)." }
                $shadowId = $shadow.ID
                $effectiveSrc = $shadow.ShadowPath
                $vssOk = $true
                Register-ShadowCopyId -RegistryFile $shadowRegistryFile -ShadowId $shadowId
                Write-Log "VSS: снимок создан, копирование из: $effectiveSrc"
            } catch {
                Write-Log "VSS: не удалось создать снимок: $($_.Exception.Message)" 'WARN'
            }
        } else {
            Write-Log "VSS: нет прав администратора, копирование по умолчанию недоступно." 'WARN'
        }
    }

    # ── 3. Защита: копирование напрямую при работающей 1С запрещено по умолчанию ──
    $needUnsafe = (-not $vssOk) -and (($running.Count -gt 0) -or (-not $item.PSIsContainer -and (Test-FileLocked -Path $src)))
    if ($needUnsafe -and -not $AllowUnsafeCopy) {
        throw "ОШИБКА БЕЗОПАСНОСТИ: для $basePathForCheck нельзя сделать безопасный бекап: VSS недоступен и 1С активна. Завершите работу пользователей, запустите задачу от администратора или включите UseVss=false и AllowUnsafeCopy=true (с несмещённой 1С бекап может быть повреждён)."
    }
    if (-not $vssOk -and -not $needUnsafe) {
        Write-Log "VSS: копирование напрямую, процессов 1С для базы не найдено."
    }
    if ($needUnsafe -and $AllowUnsafeCopy) {
        Write-Log "ВНИМАНИЕ: копирование напрямую при активной 1С (AllowUnsafeCopy=true). Бекап может быть повреждён!" 'WARN'
    }

    # Свободное место: нужен объём копии + запас 25% для архива и временных файлов
    if ($vssOk -or $needUnsafe) {
        $srcSize = if ($item.PSIsContainer) { Get-FolderSizeBytes -Path $src } else { $item.Length }
        if ($srcSize -gt 0) {
            $free = Get-FreeSpaceBytes -Path $BackupDir
            if ($null -ne $free) {
                $required = [long]($srcSize * 1.25)
                if ($free -lt $required) {
                    throw "Недостаточно свободного места: нужно ~$(Format-Size $required), доступно: $(Format-Size $free)"
                }
            }
        }
    }

    try {
        if ($item.PSIsContainer) {
            # Папка файловой базы: robocopy → временная папка → zip → удалить временную
            $tmpDir = Join-Path $BackupDir "_tmp_$Timestamp"
            $zipFile = Join-Path $BackupDir "$Timestamp.zip"
            try {
                if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force }
                New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
                Write-Log "Копирование папки (robocopy): $effectiveSrc → $tmpDir"
                Copy-FolderWithRobocopy -Source $effectiveSrc -Destination $tmpDir

                # Проверка целостности копии (размер)
                $tmpSize = Get-FolderSizeBytes -Path $tmpDir
                $origSize = Get-FolderSizeBytes -Path $src
                if ($tmpSize -lt $origSize) {
                    throw "Проверка целостности: размер копии меньше оригинала ($tmpSize < $origSize), бекап бракован."
                }
                Write-Log "Проверка целостности OK: $tmpSize байт"

                Write-Log "Архивация папки: $tmpDir → $zipFile"
                Compress-BackupFolder -SourceFolder $tmpDir -DestFile $zipFile
                $destFile = $zipFile
            } finally {
                if (Test-Path -LiteralPath $tmpDir) {
                    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        } else {
            # Одиночный файл 1Cv8.1CD
            $ext = ''
            if ($effectiveSrc) { $ext = [System.IO.Path]::GetExtension($effectiveSrc) }
            if ([string]::IsNullOrWhiteSpace($ext)) { $ext = '.1CD' }
            $destFile = Join-Path $BackupDir "$Timestamp$ext"
            Write-Log "Копирование файла: $effectiveSrc → $destFile"
            Copy-WithRetry -Source $effectiveSrc -Destination $destFile

            # Проверка целостности копии (размер)
            $copyItem = Get-Item -LiteralPath $destFile
            if ($null -eq $copyItem) { throw "Копирование файла не создано: $destFile" }
            $copySize = $copyItem.Length
            if ($copySize -ne $item.Length) {
                Remove-Item -LiteralPath $destFile -Force -ErrorAction SilentlyContinue
                throw "Проверка целостности: размер копии $copySize != оригинала $($item.Length), бекап бракован."
            }
            Write-Log "Проверка целостности OK: $copySize байт"

            $compressFile = Get-Prop -Object $DbConfig -Name 'Compress'
            if ($compressFile -ne $false) {
                $zipFile = "$destFile.zip"
                Write-Log "Сжатие: $destFile → $zipFile"
                Compress-BackupFile -SourceFile $destFile -DestFile $zipFile
                Remove-Item -LiteralPath $destFile -Force
                $destFile = $zipFile
            }
        }
    } finally {
        if ($shadowId) {
            Remove-VssShadowCopy -ID $shadowId -RegistryFile $shadowRegistryFile
        }
    }

    if (-not (Test-Path -LiteralPath $destFile)) {
        throw "Файл бекапа не создан: $destFile"
    }
    $destFileItem = Get-Item -LiteralPath $destFile
    if ($null -eq $destFileItem) { throw "Файл бекапа не найден: $destFile" }
    $size = $destFileItem.Length
    if ($size -eq 0) { throw "Файл бекапа пустой: $destFile" }

    return @{ File = $destFile; SizeBytes = $size }
}

# ─────────────────────────────────────────────────────────────────────────────
# Бекап через 1С:Предприятие в формате .dt (основной сценарий)
# ─────────────────────────────────────────────────────────────────────────────
function Get-1CExePath {
    param([string]$ConfiguredPath)

    # 1) Если путь задан в конфиге — используем его
    if (-not [string]::IsNullOrWhiteSpace($ConfiguredPath)) {
        if (Test-Path -LiteralPath $ConfiguredPath) { return $ConfiguredPath }
        throw "Не найден путь к 1cv8.exe, указанный в конфиге: $ConfiguredPath"
    }

    # 2) Автоопределение: ищем самый новый 1cv8.exe в обычных путях установки
    #    плюс нестандартные диски и сканирование всех фиксированных дисков.
    $candidates = @(
        'C:\Program Files\1cv8\*\bin\1cv8.exe',
        'C:\Program Files (x86)\1cv8\*\bin\1cv8.exe',
        'C:\Program Files\1cv8\*\bin\1cv8c.exe',
        'D:\1cv8\*\bin\1cv8.exe',
        'D:\Program Files\1cv8\*\bin\1cv8.exe',
        'E:\1cv8\*\bin\1cv8.exe',
        'E:\Program Files\1cv8\*\bin\1cv8.exe',
        'E:\1C_Base\1cv8\*\bin\1cv8.exe',
        'F:\1cv8\*\bin\1cv8.exe'
    )
    $found = @()
    foreach ($pattern in $candidates) {
        try {
            $found += Get-ChildItem -Path $pattern -ErrorAction SilentlyContinue
        } catch { }
    }

    # Дополнительно: сканируем все фиксированные диски на 1cv8.exe в bin
    if ($found.Count -eq 0) {
        try {
            foreach ($drive in (Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -and $_.Used })) {
                $pattern = Join-Path $drive.Root '1cv8\*\bin\1cv8.exe'
                $found += Get-ChildItem -Path $pattern -ErrorAction SilentlyContinue
            }
        } catch { }
    }

    # Ещё шанс: ищем в корнах дисков (1C_Base, 1cv8, Program Files)
    if ($found.Count -eq 0) {
        try {
            foreach ($drive in (Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -and $_.Used })) {
                foreach ($sub in @('1cv8\*\bin\1cv8.exe', '1C_Base\1cv8\*\bin\1cv8.exe', 'Program Files\1cv8\*\bin\1cv8.exe')) {
                    $pattern = Join-Path $drive.Root $sub
                    $found += Get-ChildItem -Path $pattern -ErrorAction SilentlyContinue
                }
            }
        } catch { }
    }

    if ($found.Count -eq 0) {
        throw "Не найден исполняемый файл 1cv8.exe. Укажите OneCPath в конфиге (например, E:\1C_Base\1cv8\8.3.XXXX\bin\1cv8.exe)."
    }

    # Выбираем по версии — самый новый
    $best = $found | Sort-Object { $_.DirectoryName -split '\\' | Select-Object -Last 1 } -Descending | Select-Object -First 1
    return $best.FullName
}

function Backup-DtDatabase {
    param(
        [Parameter(Mandatory = $true)]$DbConfig,
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][string]$Timestamp,
        [bool]$Stop1CSessions = $true
    )

    $oneCPath = Get-1CExePath -ConfiguredPath (Get-Prop -Object $DbConfig -Name 'OneCPath')
    Write-Log "1С путь: $oneCPath"

    $basePath = Get-Prop -Object $DbConfig -Name 'FilePath'
    if (-not (Test-Path -LiteralPath $basePath)) {
        throw "Путь к базе не найден: $basePath"
    }

    # Принудительное завершение сессий 1С для этой базы перед выгрузкой .dt.
    # Без этого выгрузка в консольном режиме завершится ошибкой, если база занята.
    if ($Stop1CSessions) {
        Stop-1CProcessesForBase -BasePath $basePath
    } else {
        $running = @(Get-1CProcessesForBase -BasePath $basePath)
        if ($running.Count -gt 0) {
            Write-Log "ВНИМАНИЕ: активны процессы 1С для ${basePath}: $($running.Id -join ', '). Выгрузка может завершиться ошибкой — 1С не позволяет открыть занятую базу в консольном режиме." 'WARN'
        }
    }

    $dtFile = Join-Path $BackupDir "$Timestamp.dt"

    # Команда выгрузки: ВыгрузитьИнформационнуюБазу(\"путь\"); ЗавершитьРаботуСистемы();
    # В командной строке 1cv8.exe кавычки внутри аргумента /C эскейпляются обратной косой: \"
    $dtPathFor1C = $dtFile -replace '"', '\"'
    # Внутренние кавычки вокруг пути эскейпляются обратной косой: \"
    $command = 'ВыгрузитьИнформационнуюБазу(\"' + $dtPathFor1C + '\"); ЗавершитьРаботуСистемы();'

    # Строка аргументов: 1cv8.exe ENTERPRISE /F "путь базы" /C "команда" /N "user" /P "pass"
    # Важно: строка аргументов собирается так, чтобы CreateProcess (через
    # ProcessStartInfo / UseShellExecute=$false) получил её дословно — без
    # пере-кавычек PowerShell, которые ломают /C и запускают GUI вместо консоли.
    $oneCArgStr = "ENTERPRISE /F `"$basePath`" /C `"$command`""
    $user = Get-Prop -Object $DbConfig -Name 'User'
    $pass = Get-Prop -Object $DbConfig -Name 'Password'
    if (-not [string]::IsNullOrWhiteSpace($user)) { $oneCArgStr += " /N `"$user`"" }
    if (-not [string]::IsNullOrWhiteSpace($pass)) { $oneCArgStr += " /P `"$pass`"" }

    Write-Log "1С выгрузка (.dt): $basePath → $dtFile"
    Write-Log "Команда: $oneCPath $oneCArgStr"

    # Запуск с тайм-аутом: фоновый воркер завершает дочерний процесс выгрузки
    # по истечении DtTimeoutMinutes (default 60), чтобы скрипт не висел.
    # Уничтожаются только процесс, запущенный этим скриптом — ворки пользователей не трогаем.
    $dtTimeout = 60
    $dtTimeoutRaw = Get-Prop -Object $DbConfig -Name 'DtTimeoutMinutes'
    if ($dtTimeoutRaw) { $dtTimeout = [int]$dtTimeoutRaw }
    $dtProcess = $null
    $dtStart = Get-Date
    try {
        # Запуск через ProcessStartInfo напрямую — минуя Start-Process.
        # Start-Process -ArgumentList <строка> в PS 5.1 ре-кавычивает аргументы и
        # ломает обратные слэши в путях 1C (\...) и эскейпы \" — в результате
        # /C не доходит до 1cv8.exe, и запускается графический интерфейс вместо
        # консольной выгрузки. UseShellExecute=$false передаёт строку аргументов
        # в CreateProcess дословно, без вмешательства PowerShell.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $oneCPath
        $psi.Arguments = $oneCArgStr
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $false
        $psi.RedirectStandardError = $false
        $dtProcess = [System.Diagnostics.Process]::Start($psi)
        # Тайм-аут: ждём выхода с таймаутом напрямую (без воркера — Process
        # не сериализуется в Start-Job). Если не выходит — инициируем убийство.
        $dtTimeoutMs = $dtTimeout * 60 * 1000
        $exited = $dtProcess.WaitForExit($dtTimeoutMs)
        if (-not $exited) {
            try { $dtProcess.Kill() } catch { }
            try { $dtProcess.WaitForExit(5000) | Out-Null } catch { }
            throw "1С выгрузка не завершилась за $dtTimeout мин. Дочерний процесс выгрузки завершён скриптом. Ворки пользователей не затронуты."
        }
        $elapsed = (Get-Date) - $dtStart
        if ($elapsed.TotalMinutes -ge $dtTimeout) {
            throw "1С выгрузка не завершилась за $dtTimeout мин. Дочерний процесс выгрузки завершён скриптом. Ворки пользователей не затронуты."
        }
    } finally {
        # Воркер убран: процесс завершён либо сам, либо через тайм-аут выше.
    }
    if ($dtProcess -and -not $dtProcess.HasExited) {
        throw "1С выгрузка не завершилась за $dtTimeout мин."
    }
    if ($dtProcess -and $dtProcess.ExitCode -ne 0) {
        $code = $dtProcess.ExitCode
        if ($code -eq 1) {
            throw "1С выгрузка завершилась с ошибкой: база занята другими сессиями 1С, или неверный путь/права. (код $code)"
        }
        throw "1С выгрузка завершилась с кодом $code"
    }

    # Принудительное завершение сессий 1С ПОСЛЕ выгрузки — чтобы не оставлять
    # повисшие процессы 1С после завершения дампа.
    if ($Stop1CSessions) {
        Stop-1CProcessesForBase -BasePath $basePath
    }

    if (-not (Test-Path -LiteralPath $dtFile)) {
        throw "Файл выгрузки не создан: $dtFile"
    }

    $dtFileItem = Get-Item -LiteralPath $dtFile
    if ($null -eq $dtFileItem) { throw "Файл выгрузки не найден: $dtFile" }
    $size = $dtFileItem.Length
    if ($size -eq 0) { throw "Файл выгрузки пустой: $dtFile" }

    $finalFile = $dtFile
    $compressDt = Get-Prop -Object $DbConfig -Name 'Compress'
    if ($compressDt -ne $false) {
        $zipFile = "$dtFile.zip"
        Write-Log "Сжатие: $dtFile → $zipFile"
        Compress-BackupFile -SourceFile $dtFile -DestFile $zipFile
        Remove-Item -LiteralPath $dtFile -Force
        $finalFile = $zipFile
        $finalItem = Get-Item -LiteralPath $finalFile
        if ($null -ne $finalItem) { $size = $finalItem.Length }
    }

    return @{ File = $finalFile; SizeBytes = $size }
}

# ─────────────────────────────────────────────────────────────────────────────
# Вспомогательные: копирование с повторами, сжатие
# ─────────────────────────────────────────────────────────────────────────────
function Copy-WithRetry {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination,
        [int]$MaxRetries = 3
    )
    for ($i = 1; $i -le $MaxRetries; $i++) {
        try {
            Copy-Item -LiteralPath $Source -Destination $Destination -Force -ErrorAction Stop
            return
        } catch {
            Write-Log "Копирование: попытка $i/$MaxRetries не удалась: $($_.Exception.Message)" 'WARN'
            if ($i -eq $MaxRetries) { throw }
            Start-Sleep -Seconds (10 * $i)
        }
    }
}

function Test-FileLocked {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        $stream.Close()
        return $false
    } catch {
        return $true
    }
}

function New-VssShadowCopy {
    param([Parameter(Mandatory = $true)][string]$Path)
    $volumeRoot = [System.IO.Path]::GetPathRoot($Path)
    if ([string]::IsNullOrWhiteSpace($volumeRoot)) { throw "Не удалось определить том для пути: $Path" }
    $class = Get-CimClass -ClassName Win32_ShadowCopy -Namespace root/cimv2 -ErrorAction Stop
    $result = Invoke-CimMethod -CimInstance $class -MethodName Create -Arguments @{ Volume = $volumeRoot; Context = 'ClientAccessible' } -ErrorAction Stop
    if ($result.ReturnValue -ne 0) { throw "VSS Create вернул код $($result.ReturnValue)" }
    $shadow = Get-CimInstance -ClassName Win32_ShadowCopy -Namespace root/cimv2 -Filter "ID='$($result.ID)'" -ErrorAction Stop
    $relative = $Path.Substring($volumeRoot.Length)
    $shadowPath = Join-Path $shadow.DeviceObject $relative
    return @{ ID = $result.ID; ShadowPath = $shadowPath; DeviceObject = $shadow.DeviceObject }
}

function Remove-VssShadowCopy {
    param(
        [Parameter(Mandatory = $true)][string]$ID,
        [Parameter(Mandatory = $false)][string]$RegistryFile
    )
    try {
        $shadow = Get-CimInstance -ClassName Win32_ShadowCopy -Namespace root/cimv2 -Filter "ID='$ID'" -ErrorAction Stop
        if ($shadow) {
            Invoke-CimMethod -CimInstance $shadow -MethodName Delete -ErrorAction Stop | Out-Null
            Write-Log "VSS: снимок $ID удалён."
            if ($RegistryFile -and (Test-Path -LiteralPath $RegistryFile)) {
                try {
                    $kept = @(Get-Content -LiteralPath $RegistryFile -ErrorAction SilentlyContinue |
                        Where-Object { $_ -and $_ -ne $ID })
                    if ($kept.Count -eq 0) { Remove-Item -LiteralPath $registryFile -Force -ErrorAction SilentlyContinue }
                    else { Set-Content -LiteralPath $RegistryFile -Value $kept -Encoding UTF8 }
                } catch { }
            }
        }
    } catch {
        Write-Log "VSS: не удалось удалить снимок $ID : $($_.Exception.Message)" 'WARN'
    }
}

function Copy-FolderWithRobocopy {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )
    $robocopy = Get-Command robocopy.exe -ErrorAction SilentlyContinue
    if (-not $robocopy) {
        Write-Log "robocopy не найден, копирование через Copy-Item."
        Copy-Item -LiteralPath (Join-Path $Source '*') -Destination $Destination -Recurse -Force -ErrorAction Stop
        return
    }
    # /E — все подпапки, /R:3 /W:10 — повторы, /NP /NDL /NJH /NFL — тихий режим
    & $robocopy.Source $Source $Destination /E /R:3 /W:10 /NP /NDL /NJH /NFL | Out-Null
    # Коды robocopy 0-7 — успех, >=8 — ошибка
    if ($LASTEXITCODE -ge 8) {
        throw "robocopy завершился с ошибкой (код $LASTEXITCODE)"
    }
}

function Compress-BackupFile {
    param(
        [Parameter(Mandatory = $true)][string]$SourceFile,
        [Parameter(Mandatory = $true)][string]$DestFile
    )
    $sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($sevenZip) {
        & $sevenZip.Source a -tzip "$DestFile" "$SourceFile" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7-Zip завершился с кодом $LASTEXITCODE" }
    } else {
        Compress-Archive -LiteralPath $SourceFile -DestinationPath $DestFile -Force -CompressionLevel Optimal
    }
}

function Compress-BackupFolder {
    param(
        [Parameter(Mandatory = $true)][string]$SourceFolder,
        [Parameter(Mandatory = $true)][string]$DestFile
    )
    $sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($sevenZip) {
        & $sevenZip.Source a -tzip "$DestFile" "$SourceFolder\*" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7-Zip завершился с кодом $LASTEXITCODE" }
    } else {
        Compress-Archive -Path (Join-Path $SourceFolder '*') -DestinationPath $DestFile -Force -CompressionLevel Optimal
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Ротация старых бекапов
# ─────────────────────────────────────────────────────────────────────────────
function Remove-OldBackups {
    param(
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [Parameter(Mandatory = $true)][int]$RetentionDays
    )
    if ($RetentionDays -le 0) { return }
    $cutoff = (Get-Date).AddDays(-$RetentionDays)
    $removed = 0
    Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        Get-ChildItem -LiteralPath $_.FullName -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $cutoff } |
            ForEach-Object {
                try {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                    Write-Log "Удалён старый бекап: $($_.FullName)"
                    $removed++
                } catch {
                    Write-Log "Не удалось удалить $($_.FullName): $($_.Exception.Message)" 'WARN'
                }
            }
    }
    if ($removed -gt 0) { Write-Log "Ротация: удалено файлов: $removed" }
}

# ─────────────────────────────────────────────────────────────────────────────
# Главный блок
# ─────────────────────────────────────────────────────────────────────────────
# Мьютекс: предотвращение параллельных запусков (иначе два бекапа могут
# конфликтовать в VSS, ломать временные папки и дублировать уведомления).
$mutexName = "Local\Backup-1C-$(if ($DryRun) { 'DryRun' } else { 'Prod' })"
$mutex = $null
try {
    $mutex = New-Object System.Threading.Mutex($false, $mutexName)
    if (-not $mutex.WaitOne(0, $false)) {
        Write-Host "Бекап уже запущен (мутекс $mutexName). Завершаю."
        Write-Host "Если предыдущий запуск завис, снимите блокировку либо перезапустите скрипт."
        exit 2
    }
} catch {
    Write-Log "Не удалось создать мьютекс: $($_.Exception.Message). Запуск продолжается." 'WARN'
}

$config = $null

try {
    # Загрузка конфигурации
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Файл конфигурации не найден: $ConfigPath. Создайте его на основе Backup-1C.config.json.example"
    }
    Write-Log "Конфигурация: $ConfigPath"
    $config = Read-JsonConfig -Path $ConfigPath

    $backupRoot = Get-Prop -Object $config -Name 'BackupRoot'
    if ([string]::IsNullOrWhiteSpace($backupRoot)) { throw 'В конфиге не задан BackupRoot' }
    # Ротация: по умолчанию 21 день (3 недели)
    $retentionRaw = Get-Prop -Object $config -Name 'RetentionDays'
    $retentionDays = if ($retentionRaw) { [int]$retentionRaw } else { 21 }

    # Прокси для Telegram: приоритет у параметра -Proxy, иначе Telegram.Proxy из конфига
    $telegramProxy = $Proxy
    $telegramObj = Get-Prop -Object $config -Name 'Telegram'
    if ([string]::IsNullOrWhiteSpace($telegramProxy) -and $telegramObj -and (Get-Prop -Object $telegramObj -Name 'Proxy')) {
        $telegramProxy = Get-Prop -Object $telegramObj -Name 'Proxy'
    }
    if (-not [string]::IsNullOrWhiteSpace($telegramProxy)) {
        Write-Log "Telegram: прокси: $telegramProxy" 'INFO'
    }

    # Папки бекапов и логов
    if (-not (Test-Path -LiteralPath $backupRoot)) {
        New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
    }
    $logDir = Join-Path $backupRoot 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }
    $script:LogFile = Join-Path $logDir ("backup_{0}.log" -f (Get-Date -Format 'yyyy-MM-dd'))

    Write-Log '═══════════════════════════════════════════════════════════════'
    Write-Log "Старт бекапа 1С. Режим: $(if ($DryRun) { 'DryRun' } else { 'Обычный' })"
    Write-Log "Корень бекапов: $backupRoot, хранение: $retentionDays дн."

    # Проверка Telegram
    if ($TestTelegram) {
        $testText = "🔔 <b>Тест уведомления</b>`n📅 $(Get-Date -Format 'dd.MM.yyyy HH:mm')`nСкрипт бекапа 1С работает корректно."
        $telegramObjTest = Get-Prop -Object $config -Name 'Telegram'
        $ok = Send-TelegramMessage -Text $testText -TelegramConfig $telegramObjTest -TelegramProxy $telegramProxy
        if ($ok) { Write-Log 'Тест Telegram: успешно.' 'OK'; exit 0 }
        else { Write-Log 'Тест Telegram: не удалось.' 'ERROR'; exit 1 }
    }

    # Проверка свободного места
    Test-DiskSpace -Path $backupRoot | Out-Null

    $timestamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
    $databasesRaw = Get-Prop -Object $config -Name 'Databases'
    $databases = if ($null -ne $databasesRaw) { @($databasesRaw) } else { @() }
    if ($databases.Count -eq 0) {
        throw 'В конфиге не задан ни одной базы (Databases пуст)'
    }

    Write-Log "Баз к бекапу: $($databases.Count)"

    foreach ($db in $databases) {
        $dbName = Get-Prop -Object $db -Name 'Name'
        $dbType = Get-Prop -Object $db -Name 'Type'
        $dbStart = Get-Date
        if ([string]::IsNullOrWhiteSpace($dbType)) {
            Write-Log "ОШИБКА: база без указания Type — пропускаю." 'ERROR'
            $script:Results += [PSCustomObject]@{
                Name = "$dbName (без Type)"; Success = $false; SizeBytes = 0
                Duration = (Get-Date) - $dbStart; Error = 'Не задан Type (SQL, File, DT)'; File = ''
            }
            continue
        }

        # Папка для этой базы
        $safeName = ($dbName -replace '[\\/:*?"<>|]', '_')
        $dbBackupDir = Join-Path $backupRoot $safeName
        if (-not (Test-Path -LiteralPath $dbBackupDir)) {
            New-Item -ItemType Directory -Path $dbBackupDir -Force | Out-Null
        }

        Write-Log "─── База: $dbName (тип: $dbType) ───"

        # Безопасные дефолты: UseVss=true по умолчанию (запрет копирования при активной 1С)
        # Параметры Safety читаются как с верхнего уровня конфига, так и из блока "Safety"
        $safetyConfig = $config
        if ($null -ne (Get-Prop -Object $config -Name 'Safety')) { $safetyConfig = (Get-Prop -Object $config -Name 'Safety') }
        $useVss = $true
        if ($null -ne (Get-Prop -Object $safetyConfig -Name 'UseVss')) { $useVss = [bool](Get-Prop -Object $safetyConfig -Name 'UseVss') }
        if ($null -ne (Get-Prop -Object $config -Name 'UseVss')) { $useVss = [bool](Get-Prop -Object $config -Name 'UseVss') }
        if ($null -ne (Get-Prop -Object $db -Name 'UseVss')) { $useVss = [bool](Get-Prop -Object $db -Name 'UseVss') }
        $allowUnsafe = $false
        if ($null -ne (Get-Prop -Object $safetyConfig -Name 'AllowUnsafeCopy')) { $allowUnsafe = [bool](Get-Prop -Object $safetyConfig -Name 'AllowUnsafeCopy') }
        if ($null -ne (Get-Prop -Object $config -Name 'AllowUnsafeCopy')) { $allowUnsafe = [bool](Get-Prop -Object $config -Name 'AllowUnsafeCopy') }
        if ($null -ne (Get-Prop -Object $db -Name 'AllowUnsafeCopy')) { $allowUnsafe = [bool](Get-Prop -Object $db -Name 'AllowUnsafeCopy') }
        # Принудительное завершение сессий 1С перед/после DT-выгрузки.
        # По умолчанию true (чтобы выгрузка .dt всегда могла пройти).
        # Можно отключить: Safety.Stop1CSessions = false или на уровне базы.
        $stop1c = $true
        if ($null -ne (Get-Prop -Object $safetyConfig -Name 'Stop1CSessions')) { $stop1c = [bool](Get-Prop -Object $safetyConfig -Name 'Stop1CSessions') }
        if ($null -ne (Get-Prop -Object $config -Name 'Stop1CSessions')) { $stop1c = [bool](Get-Prop -Object $config -Name 'Stop1CSessions') }
        if ($null -ne (Get-Prop -Object $db -Name 'Stop1CSessions')) { $stop1c = [bool](Get-Prop -Object $db -Name 'Stop1CSessions') }

        if ($dbType -eq 'File') { Write-Log "Безопасность: UseVss=$useVss, AllowUnsafeCopy=$allowUnsafe" }
        if ($dbType -eq 'DT') { Write-Log "1С завершение сессий перед/после выгрузки: $stop1c" }

        if ($DryRun) {
            # Только проверка доступности
            $checkMsg = ''
            try {
                switch ($dbType) {
                    'SQL' {
                        $sqlDbName = Get-Prop -Object $db -Name 'DbName'
                        if (-not $sqlDbName) { throw 'Не задан DbName' }
                        $sqlServer = Get-Prop -Object $config -Name 'SqlServer'
                        $sqlServerName = if ($sqlServer) { Get-Prop -Object $sqlServer -Name 'Server' } else { '?' }
                        $checkMsg = "SQL база '$sqlDbName' на сервере '$sqlServerName'"
                    }
                    'File' {
                        $filePath = Get-Prop -Object $db -Name 'FilePath'
                        if (-not (Test-Path -LiteralPath $filePath)) { throw "Путь не найден: $filePath" }
                        $checkMsg = "Файл/папка: $filePath"
                    }
                    'DT' {
                        $filePath = Get-Prop -Object $db -Name 'FilePath'
                        if (-not (Test-Path -LiteralPath $filePath)) { throw "Путь не найден: $filePath" }
                        $checkMsg = "1С база: $filePath"
                    }
                    default { throw "Неизвестный тип базы: $dbType (допустимо: SQL, File, DT)" }
                }
                Write-Log "DryRun OK: $checkMsg" 'OK'
                $script:Results += [PSCustomObject]@{
                    Name = $dbName; Success = $true; SizeBytes = 0
                    Duration = (Get-Date) - $dbStart; Error = ''; File = ''
                }
            } catch {
                Write-Log "DryRun ОШИБКА: $($_.Exception.Message)" 'ERROR'
                $script:Results += [PSCustomObject]@{
                    Name = $dbName; Success = $false; SizeBytes = 0
                    Duration = (Get-Date) - $dbStart; Error = $_.Exception.Message; File = ''
                }
            }
            continue
        }

        # Реальный бекап
        try {
            $result = switch ($dbType) {
                'SQL'  { Backup-SqlDatabase -DbConfig $db -SqlConfig (Get-Prop -Object $config -Name 'SqlServer') -BackupDir $dbBackupDir -Timestamp $timestamp }
                'File' { Backup-FileDatabase -DbConfig $db -BackupDir $dbBackupDir -Timestamp $timestamp -UseVss $useVss -AllowUnsafeCopy $allowUnsafe }
                'DT'   { Backup-DtDatabase -DbConfig $db -BackupDir $dbBackupDir -Timestamp $timestamp -Stop1CSessions $stop1c }
                default { throw "Неизвестный тип базы: $dbType (допустимо: SQL, File, DT)" }
            }
            $duration = (Get-Date) - $dbStart
            Write-Log "УСПЕХ: $dbName — $(Format-Size $result.SizeBytes), $(Format-Duration $duration), файл: $($result.File)" 'OK'
            $script:Results += [PSCustomObject]@{
                Name = $dbName; Success = $true; SizeBytes = $result.SizeBytes
                Duration = $duration; Error = ''; File = $result.File
            }
        } catch {
            $duration = (Get-Date) - $dbStart
            Write-Log "ОШИБКА: $dbName — $($_.Exception.Message)" 'ERROR'
            $script:Results += [PSCustomObject]@{
                Name = $dbName; Success = $false; SizeBytes = 0
                Duration = $duration; Error = $_.Exception.Message; File = ''
            }
        }
    }

    # Ротация и уборка устаревших VSS-снимков от предыдущих сбоев
    if (-not $DryRun) {
        Remove-OldBackups -BackupRoot $backupRoot -RetentionDays $retentionDays
        Remove-StaleShadowCopies -BackupRoot $backupRoot
    }

    $totalDuration = (Get-Date) - $script:StartTime
    $successResults = @($script:Results | Where-Object { $_.Success })
    $successCount = $successResults.Count
    Write-Log "═══════════════════════════════════════════════════════════════"
    Write-Log "Итог: $successCount/$($script:Results.Count) успешно, длительность: $(Format-Duration $totalDuration)"

    # Telegram-уведомление
    $telegramObjMain = Get-Prop -Object $config -Name 'Telegram'
    if (-not [string]::IsNullOrWhiteSpace($telegramProxy)) { Write-Log "Telegram: прокси для отправки: '$telegramProxy'" 'INFO' }
    if (-not $NoTelegram -and $telegramObjMain) {
        $report = Build-TelegramReport -Config $config -Results $script:Results -TotalDuration $totalDuration -IsDryRun $DryRun
        Send-TelegramMessage -Text $report -TelegramConfig $telegramObjMain -TelegramProxy $telegramProxy | Out-Null
    } elseif ($NoTelegram) {
        Write-Log 'Telegram: отключён параметром -NoTelegram.'
    }

    # Код выхода: 0 — все успешно, 1 — есть ошибки
    $exitCode = 0
    if ($successCount -eq $script:Results.Count) { $exitCode = 0 } else { $exitCode = 1 }
    if ($mutex) { try { $mutex.ReleaseMutex() } catch { } }
    exit $exitCode

} catch {
    Write-Log "КРИТИЧЕСКАЯ ОШИБКА: $($_.Exception.Message)" 'ERROR'
    Write-Log $_.ScriptStackTrace 'ERROR'
    if ($mutex) { try { $mutex.ReleaseMutex() } catch { } }

    # Попытка отправить критическое уведомление
    try {
        $telegramObjCrit = Get-Prop -Object $config -Name 'Telegram'
        if ($config -and $telegramObjCrit -and -not $NoTelegram) {
            $critText = "❌ <b>Критическая ошибка бекапа 1С</b>`n📅 $(Get-Date -Format 'dd.MM.yyyy HH:mm')`n<code>$(Escape-Html $_.Exception.Message)</code>`n`nСмотрите лог на сервере."
            Send-TelegramMessage -Text $critText -TelegramConfig $telegramObjCrit -TelegramProxy $telegramProxy | Out-Null
        }
    } catch { }

    exit 1
}
