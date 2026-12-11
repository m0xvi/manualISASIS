<#
.SYNOPSIS
    Проверка готовности рабочего ноутбука к синхронизации офисной папки с Synology NAS (Synology Drive Client).

.DESCRIPTION
    Скрипт ничего не устанавливает и не меняет — только проверяет и печатает отчёт.
    Проверяется:
      - доступность NAS по ICMP и портам 5001 (HTTPS DSM) и 6690 (Synology Drive);
      - корректность локальной папки синхронизации:
          * существует (или её можно создать), не является корнем диска;
          * не находится в профиле пользователя (C:\Users\...), в OneDrive и других облачных папках;
          * на диске NTFS (требование Synology On-demand Sync);
          * свободное место относительно объёма папки на NAS;
      - включена ли поддержка длинных путей в Windows;
      - файлы, которые Synology Drive не синхронизирует: запрещённые символы,
        путь длиннее 247 символов, имена длиннее 255 символов, «живые» файлы
        (.1CD, .mdf, .ldf, .pst, .ost, .vmdk, .vhdx), временные файлы Office (~$...);
      - количество файлов (лимит Synology Drive Client — 500 000 на один клиент).

.PARAMETER NasHost
    IP-адрес или имя NAS в офисной сети, например 192.168.1.50.

.PARAMETER LocalPath
    Локальная папка синхронизации, например D:\Synology\Работа.

.PARAMETER RemoteSizeGB
    Необязательно. Ожидаемый объём папки на NAS в ГБ — для проверки свободного места.
    Узнать можно в File Station: правый клик по папке -> Properties (Size).

.PARAMETER MaxFiles
    Предупреждать, если файлов больше этого числа (по умолчанию 450000, лимит клиента 500000).

.PARAMETER SkipFileScan
    Не обходить файлы локальной папки (быстро, если папка очень большая или это первый запуск).

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Test-DriveSyncReadiness.ps1 -NasHost 192.168.1.50 -LocalPath 'D:\Synology\Работа'

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Test-DriveSyncReadiness.ps1 -NasHost 192.168.1.50 -LocalPath 'D:\Synology\Работа' -RemoteSizeGB 120 -SkipFileScan

.NOTES
    Коды возврата:
      0 — блокирующих проблем нет (возможны предупреждения);
      1 — есть хотя бы одна блокирующая проблема (FAIL);
      2 — ошибка параметров.
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$NasHost,

    [Parameter(Mandatory = $true)]
    [string]$LocalPath,

    [Parameter(Mandatory = $false)]
    [double]$RemoteSizeGB = 0,

    [Parameter(Mandatory = $false)]
    [int]$MaxFiles = 450000,

    [switch]$SkipFileScan
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

# ---------------------------- вывод ----------------------------

$script:FailCount = 0
$script:WarnCount = 0

function Write-ItemHost {
    param([string]$Tag, [string]$Message, [string]$Color)
    Write-Host ('[' + $Tag + '] ' + $Message) -ForegroundColor $Color
    if ($Tag -eq 'WARN') { $script:WarnCount++ }
    if ($Tag -eq 'FAIL') { $script:FailCount++ }
}

function Write-Item {
    param(
        [string]$Level,
        [string]$Message
    )
    switch ($Level) {
        'OK'   { Write-ItemHost 'OK' $Message 'Green' }
        'WARN' { Write-ItemHost 'WARN' $Message 'Yellow' }
        'FAIL' { Write-ItemHost 'FAIL' $Message 'Red' }
        default { Write-ItemHost 'INFO' $Message 'Cyan' }
    }
}

function Write-Header {
    param([string]$Text)
    Write-Host ''
    Write-Host ('=== ' + $Text + ' ' + ('=' * [Math]::Max(0, 60 - $Text.Length))) -ForegroundColor White
}

# ---------------------------- параметры ----------------------------

function Test-Blank {
    param([string]$Value)
    if ($null -eq $Value) { return $true }
    return ($Value -eq '')
}

if ((Test-Blank $NasHost) -or (Test-Blank $LocalPath)) {
    Write-Host 'Укажите -NasHost и -LocalPath.'
    exit 2
}

try {
    $localFull = [System.IO.Path]::GetFullPath($LocalPath).TrimEnd('\')
} catch {
    Write-Item FAIL ("Некорректный путь локальной папки: $LocalPath")
    exit 2
}

$localFull = $localFull -replace '/', '\'
$localFull = $localFull.TrimEnd('\')

Write-Host 'Проверка готовности к Synology Drive:'
Write-Host ("  NAS:            " + $NasHost)
Write-Host ("  Локальная папка: " + $localFull)
Write-Host ("  Windows:        " + [System.Environment]::OSVersion.VersionString)

# ---------------------------- 1. NAS и порты ----------------------------

Write-Header '1. Доступность NAS (офисная сеть)'

$pingOk = $false
try {
    $pingOk = Test-Connection -ComputerName $NasHost -Count 2 -Quiet -ErrorAction Stop
} catch {
    $pingOk = $false
}
if ($pingOk) {
    Write-Item OK "NAS отвечает на ICMP ($NasHost)"
} else {
    Write-Item WARN "NAS не отвечает на ICMP — это нормально, если ICMP заблокирован. Порты проверим отдельно."
}

function Test-TcpPortConnect {
    param([string]$HostName, [int]$Port, [int]$TimeoutMs = 3000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

$port5001 = Test-TcpPortConnect -HostName $NasHost -Port 5001
$port6690 = Test-TcpPortConnect -HostName $NasHost -Port 6690

if ($port5001) {
    Write-Item OK 'TCP 5001 (HTTPS DSM) открыт — вход в Drive Client и веб-портал возможен.'
} else {
    Write-Item FAIL 'TCP 5001 закрыт. Проверьте: NAS включён, брандмауэр DSM, подсеть, закреплён ли IP.'
}
if ($port6690) {
    Write-Item OK 'TCP 6690 (Synology Drive, синхронизация) открыт.'
} else {
    Write-Item FAIL 'TCP 6690 закрыт. Клиент войдёт, но синхронизация работать не будет (брандмауэр DSM/роутера).'
}

# ---------------------------- 2. Локальная папка ----------------------------

Write-Header '2. Локальная папка синхронизации'

$driveRoot = [System.IO.Path]::GetPathRoot($localFull)
if ($localFull.TrimEnd('\') -eq $driveRoot.TrimEnd('\')) {
    Write-Item FAIL "Папка не может быть корнем диска ($driveRoot). Выберите подпапку, например D:\Synology\Работа."
}

$profilePath = [System.Environment]::GetFolderPath('UserProfile')
if ($profilePath -and $localFull.StartsWith($profilePath, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Item WARN 'Папка находится в профиле пользователя (C:\Users\...). Лучше вынести на отдельный диск/папку.'
} else {
    Write-Item OK 'Папка вне профиля пользователя.'
}

$cloudRoots = @()
foreach ($name in @('OneDrive', 'OneDriveCommercial', 'OneDriveConsumer')) {
    $p = [System.Environment]::GetEnvironmentVariable($name)
    if ($p) { $cloudRoots += $p }
}
foreach ($root in $cloudRoots) {
    if ($localFull.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Item FAIL ("Папка внутри облачной папки ($root). OneDrive/облако + Synology Drive на одних файлах — конфликты и двойная загрузка.")
        break
    }
}

if ($localFull -match '\\(OneDrive|Dropbox|Google Drive|iCloudDrive|YandexDisk)(\\|$)') {
    Write-Item FAIL 'В пути есть папка облачного клиента. Для синхронизации Drive выберите отдельный путь, например D:\Synology\...'
}

if (-not (Test-Path -LiteralPath $localFull)) {
    $parent = Split-Path -Parent $localFull
    if (Test-Path -LiteralPath $parent) {
        Write-Item WARN "Папки ещё нет — клиент создаст её при настройке задачи: $localFull"
    } else {
        Write-Item FAIL "Нет ни папки, ни родительского каталога: $parent"
    }
} else {
    Write-Item OK "Папка существует: $localFull"
}

# Файловая система и свободное место
try {
    $rootInfo = New-Object System.IO.DriveInfo($driveRoot)
    $fs = $rootInfo.DriveFormat
    $freeGB = [Math]::Round($rootInfo.AvailableFreeSpace / 1GB, 1)
    $totalGB = [Math]::Round($rootInfo.TotalSize / 1GB, 1)
    if ($fs -eq 'NTFS') {
        Write-Item OK "Файловая система $driveRoot — NTFS (On-demand Sync поддерживается)."
    } else {
        Write-Item WARN "Файловая система $driveRoot — $fs. On-demand Sync работает только на NTFS; обычная синхронизация — можно."
    }
    Write-Item INFO ("Свободно на {0}: {1} ГБ из {2} ГБ." -f $driveRoot, $freeGB, $totalGB)

    if ($RemoteSizeGB -gt 0) {
        $need = $RemoteSizeGB * 1.25   # +25% на версии, временные файлы, конфликтные копии
        if ($freeGB -lt $need) {
            Write-Item FAIL ("Для папки {0} ГБ нужно примерно {1:N1} ГБ свободного места, а есть {2} ГБ." -f $RemoteSizeGB, $need, $freeGB)
        } else {
            Write-Item OK ("Места достаточно: нужно ~{0:N1} ГБ, есть {1} ГБ." -f $need, $freeGB)
        }
    } else {
        Write-Item INFO 'Объём папки на NAS не указан (-RemoteSizeGB) — оценку свободного места пропускаю.'
    }
} catch {
    Write-Item WARN ("Не удалось определить файловую систему и свободное место: " + $_.Exception.Message)
}

# Поддержка длинных путей (для обычной синхронизации не обязательна, для длинных путей — желательна)
$longPaths = $null
try {
    $longPaths = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name 'LongPathsEnabled' -ErrorAction Stop
} catch { }
if ($longPaths -and $longPaths.LongPathsEnabled -eq 1) {
    Write-Item OK 'LongPathsEnabled=1 — длинные пути включены.'
} else {
    Write-Item WARN 'LongPathsEnabled не включён. Пути длиннее 247 символов Windows-клиент Drive всё равно не синхронизирует — сокращайте вложенность (раздел 5.3 мануала).'
}

# ---------------------------- 3. Обход файлов ----------------------------

Write-Header '3. Файлы, которые Synology Drive не синхронизирует'

if ($SkipFileScan.IsPresent) {
    Write-Item INFO 'Обход файлов отключён (-SkipFileScan).'
} elseif (-not (Test-Path -LiteralPath $localFull)) {
    Write-Item INFO 'Папки ещё нет — обход файлов пропущен.'
} else {
    $badChars = [char[]]('*', ':', '?', '\', '/', '"', '<', '>', '|')
    $liveExt = @('.1cd', '.mdf', '.ldf', '.pst', '.ost', '.vmdk', '.vhdx', '.vdi', '.db', '.sqlite')
    $fileCount = 0
    $longPaths2 = New-Object System.Collections.Generic.List[string]
    $badNames = New-Object System.Collections.Generic.List[string]
    $liveFiles = New-Object System.Collections.Generic.List[string]
    $officeTemps = 0
    $skippedDirs = 0

    try {
        $items = Get-ChildItem -LiteralPath $localFull -Recurse -Force -ErrorAction SilentlyContinue
    } catch {
        $items = @()
    }

    $seenDirs = @{}
    foreach ($item in $items) {
        # Символические ссылки и junction'ы не обходим: в Windows Client их не синхронизируют,
        # а рекурсия по ним может зациклиться.
        if ($item.PSIsContainer -and ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            $skippedDirs++
            continue
        }
        if (-not $item.PSIsContainer) { $fileCount++ }

        $full = $item.FullName
        $name = $item.Name
        $rel  = $full.Substring($localFull.Length).TrimStart('\')

        if ($name.StartsWith('~$')) { $officeTemps++; continue }

        # Windows-клиент Synology Drive не синхронизирует файлы, у которых ПОЛНЫЙ путь
        # (диск + папки + имя) длиннее 247 символов.
        if ($full.Length -gt 247) {
            if ($longPaths2.Count -lt 20) { $longPaths2.Add(('{0} симв. | {1}' -f $full.Length, $full)) }
        }
        if ($name.Length -gt 255) {
            if ($badNames.Count -lt 20) { $badNames.Add(('длина имени {0} | {1}' -f $name.Length, $rel)) }
        }
        if ($name.IndexOfAny($badChars) -ge 0 -or $name.EndsWith(' ') -or $name.EndsWith('.') -or $name.StartsWith('~')) {
            if ($badNames.Count -lt 20) { $badNames.Add(('запрещённые символы/хвост | {0}' -f $rel)) }
        }
        if (-not $item.PSIsContainer) {
            $ext = [System.IO.Path]::GetExtension($name).ToLowerInvariant()
            if ($liveExt -contains $ext) {
                if ($liveFiles.Count -lt 20) { $liveFiles.Add($rel) }
            }
        }
    }

    Write-Item INFO ("Обойдено файлов: {0:N0}." -f $fileCount)
    if ($skippedDirs -gt 0) {
        Write-Item WARN ("Пропущено папок-ссылок/junction ({0}): они не синхронизируются. Разверните их в реальные папки, если данные нужны на NAS." -f $skippedDirs)
    }

    if ($fileCount -gt $MaxFiles) {
        Write-Item FAIL ("Файлов {0:N0} — близко к лимиту клиента 500 000. Разбейте папку на несколько задач (подпапки)." -f $fileCount)
    } elseif ($fileCount -gt [Math]::Floor($MaxFiles * 0.8)) {
        Write-Item WARN ("Файлов {0:N0} — больше 80% от порога {1:N0}. Следите за производительностью." -f $fileCount, $MaxFiles)
    } else {
        Write-Item OK ("По количеству файлов ({0:N0}) запас есть." -f $fileCount)
    }

    if ($longPaths2.Count -gt 0) {
        Write-Item FAIL ("Найдено путей длиннее 247 символов (первые {0}):" -f $longPaths2.Count)
        foreach ($l in $longPaths2) { Write-Host ('         ' + $l) -ForegroundColor DarkYellow }
    } else {
        Write-Item OK 'Путей длиннее 247 символов не найдено.'
    }

    if ($badNames.Count -gt 0) {
        Write-Item FAIL ("Найдены имена с запрещёнными символами/хвостами (первые {0}):" -f $badNames.Count)
        foreach ($l in $badNames) { Write-Host ('         ' + $l) -ForegroundColor DarkYellow }
    } else {
        Write-Item OK 'Запрещённых символов и «хвостов» в именах не найдено.'
    }

    if ($liveFiles.Count -gt 0) {
        Write-Item WARN ("В папке лежат «живые» файлы, которые нельзя синхронизировать (первые {0}):" -f $liveFiles.Count)
        foreach ($l in $liveFiles) { Write-Host ('         ' + $l) -ForegroundColor DarkYellow }
        Write-Host '         Синхронизируйте бэкапы (.dt/.bak/.zip) в отдельной подпапке, а не рабочие базы.' -ForegroundColor DarkYellow
    } else {
        Write-Item OK 'Рабочих баз, PST/OST и виртуальных дисков не найдено.'
    }

    if ($officeTemps -gt 0) {
        Write-Item INFO ("Временных файлов Office (~`$...) — {0}. Они не синхронизируются, это норма." -f $officeTemps)
    }
}

# ---------------------------- Итог ----------------------------

Write-Header 'Итог'
if ($script:FailCount -eq 0 -and $script:WarnCount -eq 0) {
    Write-Host 'Всё чисто — можно создавать задачу синхронизации (раздел 3 мануала).' -ForegroundColor Green
} elseif ($script:FailCount -eq 0) {
    Write-Host ("Предупреждений: {0}. Блокирующих проблем нет — можно продолжать, но замечания учтите." -f $script:WarnCount) -ForegroundColor Yellow
} else {
    Write-Host ("Блокирующих проблем: {0}, предупреждений: {1}. Исправьте FAIL и запустите проверку снова." -f $script:FailCount, $script:WarnCount) -ForegroundColor Red
}

if ($script:FailCount -gt 0) { exit 1 }
exit 0
