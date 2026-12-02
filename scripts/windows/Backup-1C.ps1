<#
.SYNOPSIS
    Ежедневный тихий бекап файловых баз 1С:Предприятие 8 в формате .dt со сжатием в .zip и отчётом в Telegram (Windows Server 2022).

.DESCRIPTION
    Выполняет пакетную выгрузку нескольких баз 1С в .dt без открытия пользовательских окон
    через штатный пакетный режим Конфигуратора:
        1cv8.exe DESIGNER /F"<база>" /N"<юзер>" /P"<пароль>" /DumpIB"<файл.dt>"
                 /Out"<лог_1с.log>" -NoTruncate /DisableStartupDialogs /DisableStartupMessages

    Ключевые особенности:
      - Полностью тихий режим: никаких окон «1С:Предприятие» и зависших модальных диалогов.
      - Автопоиск актуальной 64-битной платформы 1cv8.exe с сортировкой по [version]
        (исключены тонкий клиент 1cv8c.exe и стартер 1cestart.exe).
      - Точное определение и закрытие сессий конкретной базы (по границе пути /F):
        сначала мягкое закрытие окна CloseMainWindow(), затем принудительное завершение
        оставшихся процессов; соседние базы с похожими именами папок не затрагиваются.
      - Тройная проверка результата: код возврата 1С + размер .dt + разбор журнала /Out
        (текст реальной ошибки 1С попадает и в лог, и в отчёт Telegram).
      - Сжатие .dt → .dt.zip через 7-Zip (если установлен) или потоковый .NET ZipFile (ZIP64,
        поддержка файлов > 2 ГБ и > 4 ГБ без лимита Compress-Archive в PowerShell 5.1).
      - Уведомления в Telegram с поддержкой HTTP/HTTPS и SOCKS5/SOCKS5h прокси
        (Invoke-RestMethod + штатный curl.exe Windows Server 2022).
      - Маскировка паролей 1С и прокси во всех логах.
      - Межсессионный мьютекс Global\Backup-1C-* с обработкой AbandonedMutexException.
      - Дополнительно поддерживаются режимы File (VSS-копия .1CD/папки) и SQL (BACKUP DATABASE).

    Коды возврата:
      0 — все базы успешно выгружены
      1 — ошибки по одной или нескольким базам / критическая ошибка
      2 — другой экземпляр бекапа уже выполняется

.PARAMETER ConfigPath
    Путь к JSON-конфигу. По умолчанию — Backup-1C.config.json рядом со скриптом.

.PARAMETER DryRun
    Проверка конфига, путей баз, наличия 1Cv8.1CD, поиска 1cv8.exe и свободного места без выгрузки и без отправки в Telegram.

.PARAMETER NoTelegram
    Выполнить бекап без отправки уведомления в Telegram.

.PARAMETER TestTelegram
    Отправить тестовое сообщение в Telegram и завершиться.

.PARAMETER Proxy
    Прокси для Telegram (http://..., socks5://..., socks5h://...). Приоритет выше, чем Telegram.Proxy в конфиге.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\Backup-1C\Backup-1C.ps1" -DryRun

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\Backup-1C\Backup-1C.ps1" -TestTelegram

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\Backup-1C\Backup-1C.ps1"
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'Backup-1C.config.json'),

    [switch]$DryRun,
    [switch]$NoTelegram,
    [switch]$TestTelegram,

    [string]$Proxy
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$global:LASTEXITCODE = 0

# ─────────────────────────────────────────────────────────────────────────────
# Глобальное состояние
# ─────────────────────────────────────────────────────────────────────────────
$script:LogFile = $null
$script:LogDir  = $null
$script:StartTime = Get-Date
[object[]]$script:Results = @()
$script:Owned1CPids = @{}

# ─────────────────────────────────────────────────────────────────────────────
# Логирование и утилиты
# ─────────────────────────────────────────────────────────────────────────────
function Write-Log {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts] [$Level] $Message"
    Write-Host $line
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
    }
}

function Get-Prop {
    param($Object, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} ГБ' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} МБ' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} КБ' -f ($Bytes / 1KB)) }
    return "$Bytes Б"
}

function Format-Duration {
    param([TimeSpan]$Duration)
    if ($Duration.TotalHours -ge 1) {
        return ('{0} ч {1} мин {2} сек' -f [int][math]::Floor($Duration.TotalHours), $Duration.Minutes, $Duration.Seconds)
    }
    if ($Duration.TotalMinutes -ge 1) {
        return ('{0} мин {1} сек' -f [int][math]::Floor($Duration.TotalMinutes), $Duration.Seconds)
    }
    return ('{0:N1} сек' -f $Duration.TotalSeconds)
}

function Escape-Html {
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')
}

function Format-SafeProxyUrl {
    param([AllowNull()][string]$ProxyUrl)
    if ([string]::IsNullOrWhiteSpace($ProxyUrl)) { return '' }
    return ($ProxyUrl -replace '(://)([^/@]+@)', '${1}***@')
}

function Normalize-InfobaseFolderPath {
    param([Parameter(Mandatory = $true)][string]$RawPath)
    $clean = $RawPath.Trim()
    # Если указали путь прямо к 1Cv8.1CD — берём родительскую папку базы
    if ($clean -match '(?i)[\\/]1Cv8\.1CD$') {
        $parent = Split-Path -Parent $clean
        if (-not [string]::IsNullOrWhiteSpace($parent)) {
            Write-Log "FilePath указывает на файл 1Cv8.1CD; использую папку базы: $parent" 'INFO'
            $clean = $parent
        }
    }
    # Убираем хвостовой слэш (кроме корня диска вида D:\), чтобы не сломать кавычки в /F"..."
    if ($clean.Length -gt 3) {
        $clean = $clean.TrimEnd('\', '/')
    }
    return $clean
}

function Test-IsAdmin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-FolderSizeBytes {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        [long]$sum = 0
        $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction Stop)
        foreach ($f in $files) {
            $sum += [long]$f.Length
        }
        return $sum
    } catch {
        Write-Log "Не удалось оценить размер папки '$Path': $($_.Exception.Message)" 'WARN'
        return [long]0
    }
}

function Get-FreeSpaceBytes {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $target = $Path
        while (-not (Test-Path -LiteralPath $target) -and -not [string]::IsNullOrWhiteSpace($target)) {
            $parent = Split-Path -Parent $target
            if ($parent -eq $target) { break }
            $target = $parent
        }
        $resolved = (Resolve-Path -LiteralPath $target -ErrorAction Stop).Path
        $root = [System.IO.Path]::GetPathRoot($resolved)
        $driveInfo = New-Object System.IO.DriveInfo($root)
        return [long]$driveInfo.AvailableFreeSpace
    } catch {
        return $null
    }
}

function Test-DiskSpace {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [long]$MinFreeBytes = 1GB,
        [long]$WarnBelowBytes = 0
    )
    $free = Get-FreeSpaceBytes -Path $Path
    if ($null -eq $free) {
        Write-Log "Не удалось проверить свободное место для '$Path'" 'WARN'
        return
    }
    try {
        $root = [System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path)
        $di = New-Object System.IO.DriveInfo($root)
        $pct = if ($di.TotalSize -gt 0) { [math]::Round(($free / $di.TotalSize) * 100, 1) } else { 100 }
        Write-Log "Диск $root свободно $(Format-Size $free) ($pct%)"
        if ($pct -lt 10) {
            Write-Log "ВНИМАНИЕ: на диске $root осталось менее 10% свободного места!" 'WARN'
        }
    } catch {
        Write-Log "Свободно на целевом томе: $(Format-Size $free)"
    }

    if ($MinFreeBytes -gt 0 -and $free -lt $MinFreeBytes) {
        throw "Недостаточно свободного места в '$Path': доступно $(Format-Size $free), минимум требуется $(Format-Size $MinFreeBytes)."
    }
    if ($WarnBelowBytes -gt 0 -and $free -lt $WarnBelowBytes) {
        Write-Log "ВНИМАНИЕ: свободного места ($(Format-Size $free)) меньше оценочного объёма ($(Format-Size $WarnBelowBytes))." 'WARN'
    }
}

function Read-JsonConfig {
    param([Parameter(Mandatory = $true)][string]$Path)

    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    # Убираем UTF-8 BOM, если файл сохраняли в Блокноте Windows
    if ($raw.Length -gt 0 -and [int][char]$raw[0] -eq 0xFEFF) {
        $raw = $raw.Substring(1)
    }

    # Автоисправление одиночных обратных слэшей внутри Windows-путей вида "C:\...\bin\1cv8.exe" ДО разбора JSON,
    # иначе последовательности \b (в \bin), \t, \n, \f, \r превращаются в управляющие символы вместо "\"
    $drivePathEvaluator = [System.Text.RegularExpressions.MatchEvaluator]{
        param($m)
        $inner = $m.Groups[1].Value
        $fixedInner = [regex]::Replace($inner, '(?<!\\)\\(?!\\)', '\\')
        return ('"' + $fixedInner + '"')
    }
    $repaired = [regex]::Replace($raw, '"([A-Za-z]:\\[^"\r\n]*)"', $drivePathEvaluator)
    if ($repaired -ne $raw) {
        Write-Log 'JSON: одиночные "\" в Windows-путях конфига автоматически экранированы (включая \bin и др.). Рекомендуется использовать "\\" в JSON.' 'WARN'
    }

    try {
        return ($repaired | ConvertFrom-Json)
    } catch {
        $fallback = [regex]::Replace($repaired, '(?<!\\)\\(?![\\/bfnrtu"\r\n\t])', '\\')
        if ($fallback -ne $repaired) {
            try {
                $parsed = $fallback | ConvertFrom-Json
                Write-Log 'JSON: конфиг прочитан после автоэкранирования обратных слэшей.' 'WARN'
                return $parsed
            } catch { }
        }
        throw "Не удалось разобрать JSON-конфиг '$Path'. В Windows-путях внутри JSON используйте двойные слэши (например `"D:\\1C\\Accounting`"). Ошибка: $($_.Exception.Message)"
    }
}

function Test-FileLocked {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $stream.Close()
        $stream.Dispose()
        return $false
    } catch {
        return $true
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Поиск платформы 1С и управление процессами 1С
# ─────────────────────────────────────────────────────────────────────────────
function Resolve-ConfiguredOneCExe {
    param([Parameter(Mandatory = $true)][string]$ConfiguredPath)

    $p = $ConfiguredPath.Trim()
    if (Test-Path -LiteralPath $p -PathType Leaf) {
        $leaf = [System.IO.Path]::GetFileName($p)
        if ($leaf -match '^(?i)1cv8c\.exe$') {
            $sibling = Join-Path (Split-Path -Parent $p) '1cv8.exe'
            if (Test-Path -LiteralPath $sibling -PathType Leaf) {
                Write-Log "В конфиге указан тонкий клиент 1cv8c.exe (не поддерживает DESIGNER /DumpIB); заменён на $sibling" 'WARN'
                return $sibling
            }
            throw "В OneCPath указан тонкий клиент '$p' (1cv8c.exe). Для пакетной выгрузки .dt нужен толстый клиент / конфигуратор 1cv8.exe."
        }
        if ($leaf -match '^(?i)1cestart\.exe$') {
            throw "В OneCPath указан интерактивный стартер '$p' (1cestart.exe). Укажите путь к 1cv8.exe конкретной версии платформы (например C:\Program Files\1cv8\8.3.xx.xxxx\bin\1cv8.exe) или оставьте OneCPath пустым для автопоиска."
        }
        return $p
    }

    if (Test-Path -LiteralPath $p -PathType Container) {
        $directExe = Join-Path $p '1cv8.exe'
        if (Test-Path -LiteralPath $directExe -PathType Leaf) { return $directExe }
        $binExe = Join-Path $p 'bin\1cv8.exe'
        if (Test-Path -LiteralPath $binExe -PathType Leaf) { return $binExe }
        [object[]]$subCandidates = @(Get-ChildItem -Path (Join-Path $p '*\bin\1cv8.exe') -File -ErrorAction SilentlyContinue)
        if ($subCandidates.Count -gt 0) {
            return (Select-BestOneCExe -Files $subCandidates)
        }
    }

    throw "Не найден исполняемый файл 1cv8.exe по пути OneCPath: '$ConfiguredPath'"
}

function Select-BestOneCExe {
    param([Parameter(Mandatory = $true)][array]$Files)

    [object[]]$scored = @()
    $seen = @{}
    foreach ($f in $Files) {
        if ($null -eq $f) { continue }
        if ($f.Name -notmatch '^(?i)1cv8\.exe$') { continue }
        $key = $f.FullName.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true

        $verFolder = if ($f.Directory -and $f.Directory.Parent) { $f.Directory.Parent.Name } else { '' }
        [version]$parsedVer = [version]'0.0.0.0'
        if (-not [version]::TryParse($verFolder, [ref]$parsedVer)) {
            try {
                $fv = $f.VersionInfo.ProductVersion
                if ([string]::IsNullOrWhiteSpace($fv)) { $fv = $f.VersionInfo.FileVersion }
                if (-not [string]::IsNullOrWhiteSpace($fv)) {
                    $cleanFv = ($fv -replace '[^\d\.]', '').Trim('.')
                    [void][version]::TryParse($cleanFv, [ref]$parsedVer)
                }
            } catch { }
        }

        $is64 = if ($f.FullName -match '(?i)Program Files \(x86\)') { 0 } else { 1 }
        $scored += [PSCustomObject]@{
            FullName = $f.FullName
            Version  = $parsedVer
            Is64Bit  = $is64
        }
    }

    if ($scored.Count -eq 0) { return $null }

    $best = $scored |
        Sort-Object -Property @{ Expression = { $_.Version }; Descending = $true }, @{ Expression = { $_.Is64Bit }; Descending = $true } |
        Select-Object -First 1
    return $best.FullName
}

function Get-1CExePath {
    param(
        [AllowNull()][string]$DbOneCPath,
        [AllowNull()][string]$GlobalOneCPath
    )

    if (-not [string]::IsNullOrWhiteSpace($DbOneCPath)) {
        return (Resolve-ConfiguredOneCExe -ConfiguredPath $DbOneCPath)
    }
    if (-not [string]::IsNullOrWhiteSpace($GlobalOneCPath)) {
        return (Resolve-ConfiguredOneCExe -ConfiguredPath $GlobalOneCPath)
    }

    # Автопоиск: ТОЛЬКО 1cv8.exe (без тонкого клиента 1cv8c.exe и стартера 1cestart.exe)
    $patterns = @(
        'C:\Program Files\1cv8\*\bin\1cv8.exe',
        'C:\Program Files (x86)\1cv8\*\bin\1cv8.exe'
    )
    try {
        $drives = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | Where-Object { $_.Root })
        foreach ($d in $drives) {
            foreach ($sub in @(
                'Program Files\1cv8\*\bin\1cv8.exe',
                'Program Files (x86)\1cv8\*\bin\1cv8.exe',
                '1cv8\*\bin\1cv8.exe',
                '1C_Base\1cv8\*\bin\1cv8.exe'
            )) {
                $patterns += (Join-Path $d.Root $sub)
            }
        }
    } catch { }

    $found = @()
    foreach ($pat in ($patterns | Select-Object -Unique)) {
        try {
            $found += @(Get-ChildItem -Path $pat -File -ErrorAction SilentlyContinue)
        } catch { }
    }

    $bestPath = Select-BestOneCExe -Files $found
    if ([string]::IsNullOrWhiteSpace($bestPath)) {
        throw 'Не найден исполняемый файл 1cv8.exe (Конфигуратор / толстый клиент). Установите платформу 1С с компонентом «Толстый клиент / Конфигуратор» или укажите путь OneCPath в конфиге.'
    }
    return $bestPath
}

function Test-CommandLineMatchesBase {
    param(
        [AllowNull()][string]$CommandLine,
        [Parameter(Mandatory = $true)][string]$BasePath
    )
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $false }
    $norm = Normalize-InfobaseFolderPath -RawPath $BasePath
    $escaped = [regex]::Escape($norm)
    # Строгая проверка границы пути: поддерживает /F"...", /F "...", File="...", File=""..."" (/IBConnectionString),
    # но НЕ совпадает с соседними папками вида D:\1C\UT_Test или D:\1C\UT2.
    $pattern = '(?i)(?:/F\s*"*|\bFile\s*=\s*"*|[""''\s])' + $escaped + '[\\/]*(?=[""'';\s]|$)'
    return ($CommandLine -match $pattern)
}

function Format-PidList {
    param([AllowNull()][object[]]$Processes)
    if ($null -eq $Processes -or $Processes.Count -eq 0) { return '' }
    [string[]]$pids = @()
    foreach ($p in $Processes) {
        $pidVal = Get-Prop -Object $p -Name 'Id'
        if ($null -ne $pidVal) { $pids += "$pidVal" }
    }
    return ($pids -join ', ')
}

function Test-DatabaseFilesLocked {
    param([Parameter(Mandatory = $true)][string]$BasePath)
    foreach ($fileName in @('1Cv8.1CD', '1Cv8.1CL')) {
        $f = Join-Path $BasePath $fileName
        if ((Test-Path -LiteralPath $f -PathType Leaf) -and (Test-FileLocked -Path $f)) {
            return $true
        }
    }
    return $false
}

function Wait-DatabaseFilesUnlocked {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [int]$TimeoutSeconds = 10
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-DatabaseFilesLocked -BasePath $BasePath)) {
            return $true
        }
        Start-Sleep -Milliseconds 300
    }
    return (-not (Test-DatabaseFilesLocked -BasePath $BasePath))
}

function Get-FileLockingPids {
    param([Parameter(Mandatory = $true)][string[]]$Paths)
    [int[]]$empty = @()
    [string[]]$existing = @($Paths | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) })
    if ($existing.Count -eq 0) { return $empty }

    try {
        if (-not ('ManualISASIS.LockFinder' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

namespace ManualISASIS {
    public static class LockFinder {
        [StructLayout(LayoutKind.Sequential)]
        struct RM_UNIQUE_PROCESS {
            public int dwProcessId;
            public FILETIME ProcessStartTime;
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct RM_PROCESS_INFO {
            public RM_UNIQUE_PROCESS Process;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string strAppName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string strServiceShortName;
            public int ApplicationType;
            public uint AppStatus;
            public uint TSSessionId;
            [MarshalAs(UnmanagedType.Bool)] public bool bRestartable;
        }
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, string strSessionKey);
        [DllImport("rstrtmgr.dll")]
        static extern int RmEndSession(uint pSessionHandle);
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        static extern int RmRegisterResources(uint pSessionHandle, uint nFiles, string[] rgsFilenames, uint nApplications, IntPtr rgApplications, uint nServices, string[] rgsServiceNames);
        [DllImport("rstrtmgr.dll")]
        static extern int RmGetList(uint dwSessionHandle, out uint pnProcInfoNeeded, ref uint pnProcInfo, [In, Out] RM_PROCESS_INFO[] rgAffectedApps, ref uint lpdwRebootReasons);

        public static int[] GetLockingPids(string[] paths) {
            var pids = new List<int>();
            uint handle;
            if (RmStartSession(out handle, 0, Guid.NewGuid().ToString()) != 0) return pids.ToArray();
            try {
                if (RmRegisterResources(handle, (uint)paths.Length, paths, 0, IntPtr.Zero, 0, null) != 0) return pids.ToArray();
                uint needed = 0, count = 0, reasons = 0;
                int res = RmGetList(handle, out needed, ref count, null, ref reasons);
                if (res == 234 && needed > 0) {
                    count = needed + 4;
                    var infos = new RM_PROCESS_INFO[count];
                    if (RmGetList(handle, out needed, ref count, infos, ref reasons) == 0) {
                        for (int i = 0; i < count; i++) pids.Add(infos[i].Process.dwProcessId);
                    }
                }
            } finally {
                RmEndSession(handle);
            }
            return pids.ToArray();
        }
    }
}
"@ -ErrorAction Stop
        }
        [int[]]$foundPids = @([ManualISASIS.LockFinder]::GetLockingPids($existing))
        return $foundPids
    } catch {
        return $empty
    }
}

function Invoke-ForceKillProcess {
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [string]$ProcessName = '1C'
    )
    if ($ProcessId -eq $PID -or $script:Owned1CPids.ContainsKey($ProcessId)) {
        return $true
    }

    $stopErr = ''
    try {
        Stop-Process -Id $ProcessId -Force -ErrorAction Stop
    } catch {
        $stopErr = $_.Exception.Message
    }

    Start-Sleep -Milliseconds 150
    if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
        return $true
    }

    # Резервный принудительный сброс дерева процессов через системный taskkill (для зависших диалогов в чужих RDP-сессиях)
    $taskkillExe = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    if (Test-Path -LiteralPath $taskkillExe -PathType Leaf) {
        try {
            $global:LASTEXITCODE = 0
            $tkOut = & $taskkillExe /F /T /PID $ProcessId 2>&1
            Start-Sleep -Milliseconds 250
            if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
                return $true
            }
            if ($tkOut) {
                $stopErr = ($tkOut | Out-String).Trim()
            }
        } catch {
            $stopErr = $_.Exception.Message
        }
    }

    $adminHint = if (-not (Test-IsAdmin)) {
        ' Запустите PowerShell «От имени администратора» или через Планировщик заданий (SYSTEM) — без повышения прав UAC Windows запрещает закрывать процессы других RDP-пользователей.'
    } else { '' }
    Write-Log "Не удалось принудительно закрыть процесс $ProcessName (PID $ProcessId): $stopErr.$adminHint" 'ERROR'
    return $false
}

function Stop-All1CClientProcesses {
    param(
        [string]$Stage = 'Очистка сессий 1С',
        [switch]$QuietWhenEmpty
    )

    # Закрываем все клиентские и стартовые процессы 1С во всех RDP-сессиях (не затрагивая серверные службы ragent/rmngr/rphost)
    [string[]]$targetNames = @('1cv8', '1cv8c', '1cv8s', '1cestart', 'dbeng8')
    [object[]]$rawProcs = @(Get-Process -Name $targetNames -ErrorAction SilentlyContinue)
    [object[]]$targets = @(
        $rawProcs | Where-Object {
            $null -ne $_ -and $_.Id -ne $PID -and (-not $script:Owned1CPids.ContainsKey([int]$_.Id))
        }
    )

    if ($targets.Count -eq 0) {
        if (-not $QuietWhenEmpty) {
            Write-Log "[$Stage] Зависших клиентских процессов 1С на сервере не обнаружено."
        }
        return
    }

    [string[]]$descList = @()
    foreach ($t in $targets) {
        $sess = '?'
        try { $sess = "$($t.SessionId)" } catch { }
        $descList += ("{0} (PID {1}, сессия {2})" -f $t.ProcessName, $t.Id, $sess)
    }
    Write-Log ("[{0}] Найдено открытых процессов 1С ({1} шт.) — принудительное закрытие: {2}" -f $Stage, $targets.Count, ($descList -join ', ')) 'WARN'

    $killedCount = 0
    foreach ($t in $targets) {
        if (Invoke-ForceKillProcess -ProcessId ([int]$t.Id) -ProcessName ([string]$t.ProcessName)) {
            $killedCount++
        }
    }

    # Ждём освобождения ядерных файловых дескрипторов после завершения процессов
    $waitUntil = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $waitUntil) {
        [object[]]$left = @(
            Get-Process -Name $targetNames -ErrorAction SilentlyContinue |
            Where-Object { $null -ne $_ -and $_.Id -ne $PID -and (-not $script:Owned1CPids.ContainsKey([int]$_.Id)) }
        )
        if ($left.Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
    Start-Sleep -Milliseconds 500

    if ($killedCount -eq $targets.Count) {
        Write-Log "[$Stage] Все клиентские процессы 1С принудительно закрыты ($killedCount шт.)." 'OK'
    } else {
        Write-Log "[$Stage] Закрыто $killedCount из $($targets.Count) процессов 1С." 'WARN'
    }
}

function Close-SmbLocksForBase {
    param([Parameter(Mandatory = $true)][string]$BasePath)
    if (-not (Test-IsAdmin)) { return }
    if (-not (Get-Command Get-SmbOpenFile -ErrorAction SilentlyContinue)) { return }
    try {
        $prefix = (Normalize-InfobaseFolderPath -RawPath $BasePath) + '\'
        [object[]]$smbFiles = @(
            Get-SmbOpenFile -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and $_.Path.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) }
        )
        if ($smbFiles.Count -eq 0) { return }
        Write-Log "Найдены сетевые SMB-блокировки файлов базы '$BasePath' ($($smbFiles.Count) шт.) — принудительно закрываю." 'WARN'
        foreach ($sf in $smbFiles) {
            try {
                Close-SmbOpenFile -FileId $sf.FileId -Force -ErrorAction SilentlyContinue
            } catch { }
        }
        Start-Sleep -Milliseconds 500
    } catch { }
}

function Stop-LockingProcessesForBase {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [bool]$Kill1CLockers = $true
    )
    [string[]]$checkFiles = @(
        (Join-Path $BasePath '1Cv8.1CD'),
        (Join-Path $BasePath '1Cv8.1CL')
    )
    [int[]]$lockPids = @(Get-FileLockingPids -Paths $checkFiles)
    if ($lockPids.Count -eq 0) { return }

    foreach ($lpid in $lockPids) {
        if ($lpid -eq $PID -or $script:Owned1CPids.ContainsKey($lpid)) { continue }
        $pObj = Get-Process -Id $lpid -ErrorAction SilentlyContinue
        if (-not $pObj) { continue }
        $pName = [string]$pObj.ProcessName
        if ($Kill1CLockers -and ($pName -match '^(?i)(1cv8|1cv8c|1cv8s|1cestart|dbeng8)')) {
            Write-Log "Файл базы '$BasePath' удерживается процессом $pName (PID $lpid) — принудительно завершаю." 'WARN'
            [void](Invoke-ForceKillProcess -ProcessId $lpid -ProcessName $pName)
        } else {
            Write-Log "ВНИМАНИЕ: файл базы '$BasePath' удерживается сторонним процессом: $pName (PID $lpid)." 'WARN'
        }
    }
}

function Get-1CProcessesForBase {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [switch]$DumpOnly
    )
    [object[]]$found = @()
    try {
        [object[]]$procs = @(Get-CimInstance Win32_Process -Filter "Name='1cv8.exe' OR Name='1cv8c.exe' OR Name='1cv8s.exe'" -ErrorAction Stop)
        foreach ($proc in $procs) {
            if ($proc.ProcessId -eq $PID -or $script:Owned1CPids.ContainsKey([int]$proc.ProcessId)) { continue }
            $cmd = $proc.CommandLine
            if (-not (Test-CommandLineMatchesBase -CommandLine $cmd -BasePath $BasePath)) { continue }
            if ($DumpOnly -and ($cmd -notmatch '(?i)/DumpIB')) { continue }
            $found += [PSCustomObject]@{
                Id          = [int]$proc.ProcessId
                Name        = [string]$proc.Name
                CommandLine = [string]$cmd
            }
        }
    } catch {
        Write-Log "Не удалось получить список процессов 1С через WMI/CIM: $($_.Exception.Message)" 'WARN'
    }
    return $found
}

function Stop-StaleDumpProcesses {
    param([Parameter(Mandatory = $true)][string]$BasePath)
    [object[]]$stale = @(Get-1CProcessesForBase -BasePath $BasePath -DumpOnly)
    if ($stale.Count -eq 0) { return }
    Write-Log "Найдены зависшие процессы прошлых выгрузок /DumpIB для '$BasePath' (PID: $(Format-PidList $stale)) — завершаю." 'WARN'
    foreach ($p in $stale) {
        [void](Invoke-ForceKillProcess -ProcessId ([int]$p.Id) -ProcessName ([string]$p.Name))
    }
    Start-Sleep -Seconds 2
}

function Stop-1CProcessesForBase {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [int]$ForceWaitSeconds = 3
    )

    [object[]]$procs = @(Get-1CProcessesForBase -BasePath $BasePath)
    if ($procs.Count -eq 0) {
        Write-Log "Активных локальных сессий 1С по командной строке для '$BasePath' не обнаружено."
        return
    }

    Write-Log "Принудительное закрытие сессий 1С для '$BasePath': $($procs.Count) (PID: $(Format-PidList $procs))..." 'WARN'
    foreach ($proc in $procs) {
        [void](Invoke-ForceKillProcess -ProcessId ([int]$proc.Id) -ProcessName ([string]$proc.Name))
    }
    if ($ForceWaitSeconds -gt 0) {
        Start-Sleep -Seconds $ForceWaitSeconds
    }
}

function Read-1COutLog {
    param([Parameter(Mandatory = $true)][string]$LogPath)
    if (-not (Test-Path -LiteralPath $LogPath)) { return '' }
    try {
        [byte[]]$bytes = [System.IO.File]::ReadAllBytes($LogPath)
        if ($null -eq $bytes -or $bytes.Length -eq 0) { return '' }
        # UTF-8 с BOM
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            return ([System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)).Trim()
        }
        # Пробуем строгий UTF-8 без BOM; если байты невалидны — 1С записала журнал в Windows-1251 / системной ANSI
        try {
            $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
            return ($strictUtf8.GetString($bytes)).Trim()
        } catch {
            try {
                return ([System.Text.Encoding]::GetEncoding(1251).GetString($bytes)).Trim()
            } catch {
                return ([System.Text.Encoding]::Default.GetString($bytes)).Trim()
            }
        }
    } catch {
        return ''
    }
}

function Format-1COutSummary {
    param([AllowNull()][string]$LogText)
    if ([string]::IsNullOrWhiteSpace($LogText)) { return '' }
    [object[]]$lines = @($LogText -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -eq 0) { return '' }
    $joined = ($lines | Select-Object -First 6) -join ' | '
    if ($joined.Length -gt 350) {
        $joined = $joined.Substring(0, 350) + '...'
    }
    return $joined
}

# ─────────────────────────────────────────────────────────────────────────────
# Бекап .dt через Конфигуратор 1С в пакетном тихом режиме (основной сценарий)
# ─────────────────────────────────────────────────────────────────────────────
function Backup-DtDatabase {
    param(
        [Parameter(Mandatory = $true)]$DbConfig,
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][string]$LogDir,
        [Parameter(Mandatory = $true)][string]$SafeDbName,
        [Parameter(Mandatory = $true)][string]$Timestamp,
        [AllowNull()][string]$GlobalOneCPath = $null,
        [bool]$Stop1CSessions = $true,
        [bool]$ForceKillAll1C = $true,
        [long]$MinFreeBytes = 1GB
    )

    $oneCPath = Get-1CExePath -DbOneCPath (Get-Prop -Object $DbConfig -Name 'OneCPath') -GlobalOneCPath $GlobalOneCPath
    Write-Log "Платформа 1С: $oneCPath"

    $serverPath = Get-Prop -Object $DbConfig -Name 'ServerPath'
    $rawFilePath = Get-Prop -Object $DbConfig -Name 'FilePath'
    $isServerBase = (-not [string]::IsNullOrWhiteSpace($serverPath))

    $basePath = ''
    $estimatedSourceBytes = [long]0

    if (-not $isServerBase) {
        if ([string]::IsNullOrWhiteSpace($rawFilePath)) {
            throw 'Не задан FilePath (путь к папке файловой базы 1С).'
        }
        $basePath = Normalize-InfobaseFolderPath -RawPath $rawFilePath
        if (-not (Test-Path -LiteralPath $basePath -PathType Container)) {
            throw "Папка информационной базы не найдена: $basePath"
        }
        $cdFile = Join-Path $basePath '1Cv8.1CD'
        if (-not (Test-Path -LiteralPath $cdFile -PathType Leaf)) {
            throw "В папке '$basePath' не найден файл базы данных 1Cv8.1CD."
        }
        $estimatedSourceBytes = Get-FolderSizeBytes -Path $basePath
        Write-Log "Файловая база: $basePath (объём папки: $(Format-Size $estimatedSourceBytes))"
    } else {
        $serverPath = $serverPath.Trim()
        Write-Log "Клиент-серверная база: $serverPath"
    }

    # Проверка свободного места до запуска выгрузки
    Test-DiskSpace -Path $BackupDir -MinFreeBytes $MinFreeBytes -WarnBelowBytes $estimatedSourceBytes

    # Принудительное закрытие сеансов 1С и снятие блокировок перед выгрузкой
    if (-not $isServerBase) {
        if ($Stop1CSessions) {
            if ($ForceKillAll1C) {
                Stop-All1CClientProcesses -Stage "Перед выгрузкой '$SafeDbName'" -QuietWhenEmpty
            } else {
                Stop-StaleDumpProcesses -BasePath $basePath
                Stop-1CProcessesForBase -BasePath $basePath
            }
            Close-SmbLocksForBase -BasePath $basePath
            Stop-LockingProcessesForBase -BasePath $basePath -Kill1CLockers $true
            [void](Wait-DatabaseFilesUnlocked -BasePath $basePath -TimeoutSeconds 10)
        } else {
            Stop-StaleDumpProcesses -BasePath $basePath
            [object[]]$running = @(Get-1CProcessesForBase -BasePath $basePath)
            if ($running.Count -gt 0) {
                Write-Log "ВНИМАНИЕ: база открыта в процессах 1С (PID: $(Format-PidList $running)), а Stop1CSessions=false. Конфигуратор требует монопольного доступа." 'WARN'
            }
        }

        if (Test-DatabaseFilesLocked -BasePath $basePath) {
            Stop-LockingProcessesForBase -BasePath $basePath -Kill1CLockers $false
            Write-Log "ВНИМАНИЕ: файлы базы '$basePath' всё ещё удерживаются процессом (проверьте права Администратора, веб-публикацию IIS/Apache или сетевую шару). Пробую пакетную выгрузку..." 'WARN'
        }
    }

    $dtFile     = Join-Path $BackupDir "$Timestamp.dt"
    $oneCOutLog = Join-Path $LogDir ("1c_{0}_{1}.log" -f $SafeDbName, $Timestamp)

    $user   = Get-Prop -Object $DbConfig -Name 'User'
    $pass   = Get-Prop -Object $DbConfig -Name 'Password'
    $ucCode = Get-Prop -Object $DbConfig -Name 'UcCode'

    # Формируем аргументы пакетного запуска Конфигуратора параллельно с замаскированной копией для лога
    $argParts = @('DESIGNER')
    $logParts = @('DESIGNER')

    if ($isServerBase) {
        $escapedSrv = $serverPath -replace '"', '""'
        $argParts += ('/S"{0}"' -f $escapedSrv)
        $logParts += ('/S"{0}"' -f $escapedSrv)
    } else {
        $argParts += ('/F"{0}"' -f $basePath)
        $logParts += ('/F"{0}"' -f $basePath)
    }

    if (-not [string]::IsNullOrWhiteSpace($user)) {
        $escapedUser = $user -replace '"', '""'
        $argParts += ('/N"{0}"' -f $escapedUser)
        $logParts += ('/N"{0}"' -f $escapedUser)
    }
    if (-not [string]::IsNullOrEmpty($pass)) {
        $escapedPass = $pass -replace '"', '""'
        $argParts += ('/P"{0}"' -f $escapedPass)
        $logParts += '/P"***"'
    }
    if (-not [string]::IsNullOrWhiteSpace($ucCode)) {
        $escapedUc = $ucCode -replace '"', '""'
        $argParts += ('/UC"{0}"' -f $escapedUc)
        $logParts += ('/UC"{0}"' -f $escapedUc)
    }

    $tailArgs = @(
        ('/DumpIB"{0}"' -f $dtFile),
        ('/Out"{0}"' -f $oneCOutLog),
        '-NoTruncate',
        '/DisableSplash',
        '/DisableStartupDialogs',
        '/DisableStartupMessages'
    )
    $argParts += $tailArgs
    $logParts += $tailArgs

    $oneCArgStr   = $argParts -join ' '
    $maskedArgStr = $logParts -join ' '

    $dtTimeout = 120
    $dtTimeoutRaw = Get-Prop -Object $DbConfig -Name 'DtTimeoutMinutes'
    if ($dtTimeoutRaw -and [int]$dtTimeoutRaw -gt 0) {
        $dtTimeout = [int]$dtTimeoutRaw
    }
    [int]$dtTimeoutMs = [int][math]::Min(([long]$dtTimeout * 60000L), [long][int]::MaxValue)

    Write-Log "Выгрузка .dt: $(if ($isServerBase) { $serverPath } else { $basePath }) → $dtFile"
    Write-Log "Команда: `"$oneCPath`" $maskedArgStr"

    $maxDumpAttempts = if ($Stop1CSessions -and -not $isServerBase) { 3 } else { 1 }
    $oneCLogText = ''
    $oneCSummary = ''
    $exitCode    = 1

    for ($attempt = 1; $attempt -le $maxDumpAttempts; $attempt++) {
        if ($attempt -gt 1) {
            if (Test-Path -LiteralPath $dtFile) {
                Remove-Item -LiteralPath $dtFile -Force -ErrorAction SilentlyContinue
            }
            if (Test-Path -LiteralPath $oneCOutLog) {
                Remove-Item -LiteralPath $oneCOutLog -Force -ErrorAction SilentlyContinue
            }
            if ($ForceKillAll1C) {
                Stop-All1CClientProcesses -Stage "Повторная очистка перед '$SafeDbName' (попытка $attempt/$maxDumpAttempts)"
            } else {
                Stop-1CProcessesForBase -BasePath $basePath
            }
            Close-SmbLocksForBase -BasePath $basePath
            Stop-LockingProcessesForBase -BasePath $basePath -Kill1CLockers $true
            [void](Wait-DatabaseFilesUnlocked -BasePath $basePath -TimeoutSeconds 10)
            Start-Sleep -Seconds 3
        }

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $oneCPath
        $psi.Arguments              = $oneCArgStr
        $psi.WorkingDirectory       = $BackupDir
        $psi.UseShellExecute        = $false
        $psi.CreateNoWindow         = $true
        $psi.WindowStyle            = [System.Diagnostics.ProcessWindowStyle]::Hidden
        $psi.RedirectStandardOutput = $false
        $psi.RedirectStandardError  = $false

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $dtProcess = [System.Diagnostics.Process]::Start($psi)
        if ($null -eq $dtProcess) {
            throw "Не удалось запустить процесс 1cv8.exe: $oneCPath"
        }
        [int]$dtPid = [int]$dtProcess.Id
        $script:Owned1CPids[$dtPid] = $true
        Write-Log "Конфигуратор запущен в пакетном режиме (PID $dtPid, лимит $dtTimeout мин$(if ($maxDumpAttempts -gt 1 -and $attempt -gt 1) { ", попытка $attempt/$maxDumpAttempts" } else { '' }))."

        $exited = $false
        try {
            $exited = $dtProcess.WaitForExit($dtTimeoutMs)
            if (-not $exited) {
                try { $dtProcess.Kill() } catch { }
                try { [void]$dtProcess.WaitForExit(5000) } catch { }
                $sw.Stop()
                $timeoutLog = Format-1COutSummary -LogText (Read-1COutLog -LogPath $oneCOutLog)
                if (Test-Path -LiteralPath $dtFile) {
                    Remove-Item -LiteralPath $dtFile -Force -ErrorAction SilentlyContinue
                }
                $extra = if ($timeoutLog) { " Журнал 1С: $timeoutLog" } else { '' }
                throw "Превышен таймаут выгрузки ($dtTimeout мин), процесс PID $dtPid завершён.$extra"
            }
            $sw.Stop()
            $exitCode = $dtProcess.ExitCode
        } finally {
            $script:Owned1CPids.Remove($dtPid) | Out-Null
            try { $dtProcess.Dispose() } catch { }
        }

        $oneCLogText = Read-1COutLog -LogPath $oneCOutLog
        $oneCSummary = Format-1COutSummary -LogText $oneCLogText
        Write-Log ("Конфигуратор завершился за {0}, код возврата: {1}" -f (Format-Duration $sw.Elapsed), $exitCode)
        if ($oneCSummary) {
            Write-Log "Журнал 1С (/Out): $oneCSummary"
        }

        if ($exitCode -eq 0) {
            break
        }

        if (Test-Path -LiteralPath $dtFile) {
            Remove-Item -LiteralPath $dtFile -Force -ErrorAction SilentlyContinue
        }

        $isLockConflict = ($oneCLogText -match '(?i)(исключительной блокировки|exclusive lock|Активны сеансы|конфликт блокировок|заблокирована)')
        if ($isLockConflict -and $attempt -lt $maxDumpAttempts) {
            Write-Log "База всё ещё удерживалась сеансом ($oneCSummary). Повторяю принудительное закрытие сеансов и выгрузку ($($attempt + 1)/$maxDumpAttempts)..." 'WARN'
            continue
        }

        $reason = if ($oneCSummary) { $oneCSummary } else { 'подробности отсутствуют (проверьте права доступа, лицензию 1С и блокировку базы)' }
        throw "1С завершилась с кодом ${exitCode}: $reason"
    }

    # Проверка 2: существование и минимальный размер .dt (даже пустая база 1С в .dt > 10 КБ)
    if (-not (Test-Path -LiteralPath $dtFile -PathType Leaf)) {
        $reason = if ($oneCSummary) { " Журнал 1С: $oneCSummary" } else { '' }
        throw "Файл выгрузки не создан: $dtFile.$reason"
    }

    $minDtBytes = 4096
    $minDtRaw = Get-Prop -Object $DbConfig -Name 'MinDtSizeBytes'
    if ($null -ne $minDtRaw -and [long]$minDtRaw -gt 0) {
        $minDtBytes = [long]$minDtRaw
    }

    $dtItem = Get-Item -LiteralPath $dtFile -ErrorAction Stop
    $dtSize = [long]$dtItem.Length
    if ($dtSize -lt $minDtBytes) {
        Remove-Item -LiteralPath $dtFile -Force -ErrorAction SilentlyContinue
        $reason = if ($oneCSummary) { " Журнал 1С: $oneCSummary" } else { '' }
        throw "Файл выгрузки повреждён или пуст ($dtSize байт < $minDtBytes байт).$reason"
    }

    # Проверка 3: отсутствие ошибок в журнале /Out от 1С
    $hasSuccessPhrase = ($oneCLogText -match '(?i)(успешно завершена|dump.*succeeded|completed successfully)')
    $hasErrorLine     = ($oneCLogText -match '(?im)^\s*(ошибка|error)\b')
    if ($hasErrorLine -and -not $hasSuccessPhrase) {
        Remove-Item -LiteralPath $dtFile -Force -ErrorAction SilentlyContinue
        throw "В журнале 1С зафиксирована ошибка выгрузки: $oneCSummary"
    }

    Write-Log "Дамп .dt создан: $dtFile ($(Format-Size $dtSize))" 'OK'

    # Сжатие .dt → .dt.zip (по умолчанию включено)
    $finalFile = $dtFile
    $finalSize = $dtSize
    $compressDt = Get-Prop -Object $DbConfig -Name 'Compress'
    if ($compressDt -ne $false) {
        $zipFile = "$dtFile.zip"
        Write-Log "Сжатие дампа: $dtFile → $zipFile"
        Compress-BackupFile -SourceFile $dtFile -DestFile $zipFile
        $zipItem = Get-Item -LiteralPath $zipFile -ErrorAction Stop
        if ($zipItem.Length -le 0) {
            Remove-Item -LiteralPath $zipFile -Force -ErrorAction SilentlyContinue
            throw "Архив получился пустым: $zipFile"
        }
        Remove-Item -LiteralPath $dtFile -Force -ErrorAction Stop
        $finalFile = $zipFile
        $finalSize = [long]$zipItem.Length
        Write-Log "Архив готов: $finalFile ($(Format-Size $finalSize))" 'OK'
    }

    return @{
        File      = $finalFile
        SizeBytes = $finalSize
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Дополнительные режимы: File (VSS) и SQL (BACKUP DATABASE)
# ─────────────────────────────────────────────────────────────────────────────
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
                [object[]]$kept = @(Get-Content -LiteralPath $RegistryFile -ErrorAction SilentlyContinue | Where-Object { $_ -and $_ -ne $ID })
                if ($kept.Count -eq 0) { Remove-Item -LiteralPath $RegistryFile -Force -ErrorAction SilentlyContinue }
                else { Set-Content -LiteralPath $RegistryFile -Value $kept -Encoding UTF8 -ErrorAction SilentlyContinue }
            }
        }
    } catch {
        Write-Log "VSS: не удалось удалить снимок $ID : $($_.Exception.Message)" 'WARN'
    }
}

function Remove-StaleShadowCopies {
    param(
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [int]$IdleHours = 2
    )
    $registryFile = Get-ShadowRegistryFile -BackupRoot $BackupRoot
    if (-not (Test-Path -LiteralPath $registryFile)) { return }
    $cutoff = (Get-Date).AddHours(-$IdleHours)
    [object[]]$ids = @(Get-Content -LiteralPath $registryFile -ErrorAction SilentlyContinue | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($ids.Count -eq 0) { return }
    try {
        [object[]]$shadows = @(Get-CimInstance Win32_ShadowCopy -Namespace root/cimv2 -ErrorAction Stop)
    } catch {
        Write-Log "VSS: не удалось получить список снимков: $($_.Exception.Message)" 'WARN'
        return
    }
    [object[]]$kept = @()
    foreach ($id in $ids) {
        $s = $shadows | Where-Object { $_.ID -eq $id } | Select-Object -First 1
        if (-not $s) { continue }
        if ($s.InstallDate -lt $cutoff) {
            try {
                Invoke-CimMethod -CimInstance $s -MethodName Delete -ErrorAction Stop | Out-Null
                Write-Log "VSS: удалён устаревший снимок $id от $($s.InstallDate)"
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
            Start-Sleep -Seconds (5 * $i)
        }
    }
}

function Copy-FolderWithRobocopy {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )
    $robocopy = Get-Command robocopy.exe -ErrorAction SilentlyContinue
    if (-not $robocopy) {
        Copy-Item -LiteralPath (Join-Path $Source '*') -Destination $Destination -Recurse -Force -ErrorAction Stop
        return
    }
    $global:LASTEXITCODE = 0
    & $robocopy.Source $Source $Destination /E /R:3 /W:5 /NP /NDL /NJH /NFL | Out-Null
    if ($LASTEXITCODE -ge 8) {
        throw "robocopy завершился с ошибкой (код $LASTEXITCODE)"
    }
}

function Backup-FileDatabase {
    param(
        [Parameter(Mandatory = $true)]$DbConfig,
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][string]$Timestamp,
        [bool]$UseVss = $true,
        [bool]$AllowUnsafeCopy = $false
    )

    $src = Get-Prop -Object $DbConfig -Name 'FilePath'
    if ([string]::IsNullOrWhiteSpace($src) -or -not (Test-Path -LiteralPath $src)) {
        throw "Исходный путь не найден: $src"
    }

    $item = Get-Item -LiteralPath $src -ErrorAction Stop
    $destFile = $null
    $shadowId = $null
    $effectiveSrc = $src
    $shadowRegistryFile = Get-ShadowRegistryFile -BackupRoot $BackupRoot

    $basePathForCheck = if ($item.PSIsContainer) { $src } else { $item.DirectoryName }
    [object[]]$running = @(Get-1CProcessesForBase -BasePath $basePathForCheck)
    if ($running.Count -gt 0) {
        Write-Log "Активны процессы 1С для '${basePathForCheck}': PID $(Format-PidList $running)" 'WARN'
    }

    $vssOk = $false
    if ($UseVss) {
        if (Test-IsAdmin) {
            try {
                $shadow = New-VssShadowCopy -Path $src
                $shadowId = $shadow.ID
                $effectiveSrc = $shadow.ShadowPath
                $vssOk = $true
                Register-ShadowCopyId -RegistryFile $shadowRegistryFile -ShadowId $shadowId
                Write-Log "VSS: снимок создан ($shadowId)"
            } catch {
                Write-Log "VSS: не удалось создать снимок: $($_.Exception.Message)" 'WARN'
            }
        } else {
            Write-Log 'VSS: скрипт запущен без прав администратора, создание теневой копии недоступно.' 'WARN'
        }
    }

    $needUnsafe = (-not $vssOk) -and (($running.Count -gt 0) -or (-not $item.PSIsContainer -and (Test-FileLocked -Path $src)))
    if ($needUnsafe -and -not $AllowUnsafeCopy) {
        throw "Нельзя безопасно скопировать '$basePathForCheck': VSS недоступен, а база открыта в 1С."
    }

    $srcSize = if ($item.PSIsContainer) { Get-FolderSizeBytes -Path $src } else { [long]$item.Length }
    if ($srcSize -gt 0) {
        Test-DiskSpace -Path $BackupDir -MinFreeBytes ([long]($srcSize * 1.25))
    }

    try {
        if ($item.PSIsContainer) {
            $tmpDir = Join-Path $BackupDir "_tmp_$Timestamp"
            $zipFile = Join-Path $BackupDir "$Timestamp.zip"
            try {
                if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force }
                New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
                Copy-FolderWithRobocopy -Source $effectiveSrc -Destination $tmpDir
                $tmpSize = Get-FolderSizeBytes -Path $tmpDir
                if ($tmpSize -lt $srcSize) {
                    throw "Размер копии меньше оригинала ($tmpSize < $srcSize)."
                }
                Compress-BackupFolder -SourceFolder $tmpDir -DestFile $zipFile
                $destFile = $zipFile
            } finally {
                if (Test-Path -LiteralPath $tmpDir) {
                    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        } else {
            $ext = [System.IO.Path]::GetExtension($effectiveSrc)
            if ([string]::IsNullOrWhiteSpace($ext)) { $ext = '.1CD' }
            $destFile = Join-Path $BackupDir "$Timestamp$ext"
            Copy-WithRetry -Source $effectiveSrc -Destination $destFile
            $copyItem = Get-Item -LiteralPath $destFile -ErrorAction Stop
            if ($copyItem.Length -ne $item.Length) {
                Remove-Item -LiteralPath $destFile -Force -ErrorAction SilentlyContinue
                throw "Размер копии ($($copyItem.Length)) не совпадает с оригиналом ($($item.Length))."
            }
            $compressFile = Get-Prop -Object $DbConfig -Name 'Compress'
            if ($compressFile -ne $false) {
                $zipFile = "$destFile.zip"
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

    $destItem = Get-Item -LiteralPath $destFile -ErrorAction Stop
    if ($destItem.Length -le 0) { throw "Файл бекапа пустой: $destFile" }
    return @{ File = $destFile; SizeBytes = [long]$destItem.Length }
}

function Backup-SqlDatabase {
    param(
        [Parameter(Mandatory = $true)]$DbConfig,
        [Parameter(Mandatory = $true)]$SqlConfig,
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][string]$Timestamp
    )

    $dbName = Get-Prop -Object $DbConfig -Name 'DbName'
    if ([string]::IsNullOrWhiteSpace($dbName)) { throw 'SQL: не задан DbName в конфиге базы.' }
    if ($null -eq $SqlConfig) { throw 'SQL: не задана секция SqlServer в конфиге.' }

    $bakFile = Join-Path $BackupDir "$Timestamp.bak"
    $finalFile = $bakFile

    $bakPathEscaped = $bakFile.Replace("'", "''")
    $dbNameEscaped  = $dbName.Replace(']', ']]')
    $sql = "BACKUP DATABASE [$dbNameEscaped] TO DISK = N'$bakPathEscaped' WITH INIT, COMPRESSION, CHECKSUM, STATS = 10;"

    $server = Get-Prop -Object $SqlConfig -Name 'Server'
    if ([string]::IsNullOrWhiteSpace($server)) { throw 'SQL: не задан SqlServer.Server.' }
    $sqlInstance = Get-Prop -Object $SqlConfig -Name 'Instance'
    if (-not [string]::IsNullOrWhiteSpace($sqlInstance)) { $server = "$server\$sqlInstance" }

    if (Get-Prop -Object $SqlConfig -Name 'UseWindowsAuth') {
        $connString = "Server=$server;Database=master;Integrated Security=True;Connect Timeout=30;"
    } else {
        $sqlUser = Get-Prop -Object $SqlConfig -Name 'User'
        $sqlPass = Get-Prop -Object $SqlConfig -Name 'Password'
        if ([string]::IsNullOrWhiteSpace($sqlUser)) { throw 'SQL: не задан SqlServer.User (или включите UseWindowsAuth).' }
        $connString = "Server=$server;Database=master;User Id=$sqlUser;Password=$sqlPass;Connect Timeout=30;"
    }

    Write-Log "SQL бекап: [$dbName] → $bakFile"
    $conn = New-Object System.Data.SqlClient.SqlConnection($connString)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $sql
        $cmd.CommandTimeout = 7200
        [void]$cmd.ExecuteNonQuery()
    } finally {
        $conn.Close()
        $conn.Dispose()
    }

    $bakItem = Get-Item -LiteralPath $bakFile -ErrorAction Stop
    $size = [long]$bakItem.Length
    if ($size -le 0) { throw "Файл SQL-бекапа пустой: $bakFile" }

    $compressSql = Get-Prop -Object $DbConfig -Name 'Compress'
    if ($compressSql -ne $false) {
        $zipFile = "$bakFile.zip"
        Compress-BackupFile -SourceFile $bakFile -DestFile $zipFile
        Remove-Item -LiteralPath $bakFile -Force
        $finalFile = $zipFile
        $size = [long](Get-Item -LiteralPath $finalFile -ErrorAction Stop).Length
    }

    return @{ File = $finalFile; SizeBytes = $size }
}

# ─────────────────────────────────────────────────────────────────────────────
# Сжатие (7-Zip или потоковый .NET ZipFile с поддержкой ZIP64 > 2 ГБ / > 4 ГБ)
# ─────────────────────────────────────────────────────────────────────────────
function Get-7ZipPath {
    $cmd = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) { return $cmd.Source }
    foreach ($candidate in @(
        'C:\Program Files\7-Zip\7z.exe',
        'C:\Program Files (x86)\7-Zip\7z.exe'
    )) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
}

function Compress-BackupFile {
    param(
        [Parameter(Mandatory = $true)][string]$SourceFile,
        [Parameter(Mandatory = $true)][string]$DestFile
    )
    if (Test-Path -LiteralPath $DestFile) {
        Remove-Item -LiteralPath $DestFile -Force -ErrorAction Stop
    }

    $sevenZip = Get-7ZipPath
    if ($sevenZip) {
        $global:LASTEXITCODE = 0
        & $sevenZip a -tzip -mx=5 -y "$DestFile" "$SourceFile" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Remove-Item -LiteralPath $DestFile -Force -ErrorAction SilentlyContinue
            throw "7-Zip завершился с кодом $LASTEXITCODE"
        }
        return
    }

    # Встроенный .NET ZipFile (поддерживает ZIP64 для файлов > 2 ГБ, в отличие от Compress-Archive в PS 5.1)
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = $null
    try {
        $zip = [System.IO.Compression.ZipFile]::Open($DestFile, [System.IO.Compression.ZipArchiveMode]::Create)
        $entryName = [System.IO.Path]::GetFileName($SourceFile)
        [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
            $zip,
            $SourceFile,
            $entryName,
            [System.IO.Compression.CompressionLevel]::Optimal
        )
    } catch {
        if ($zip) { try { $zip.Dispose() } catch { }; $zip = $null }
        Remove-Item -LiteralPath $DestFile -Force -ErrorAction SilentlyContinue
        throw "Ошибка архивации '$SourceFile': $($_.Exception.Message)"
    } finally {
        if ($zip) { try { $zip.Dispose() } catch { } }
    }
}

function Compress-BackupFolder {
    param(
        [Parameter(Mandatory = $true)][string]$SourceFolder,
        [Parameter(Mandatory = $true)][string]$DestFile
    )
    if (Test-Path -LiteralPath $DestFile) {
        Remove-Item -LiteralPath $DestFile -Force -ErrorAction Stop
    }

    $sevenZip = Get-7ZipPath
    if ($sevenZip) {
        $global:LASTEXITCODE = 0
        & $sevenZip a -tzip -mx=5 -y "$DestFile" "$SourceFolder\*" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Remove-Item -LiteralPath $DestFile -Force -ErrorAction SilentlyContinue
            throw "7-Zip завершился с кодом $LASTEXITCODE"
        }
        return
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    try {
        [System.IO.Compression.ZipFile]::CreateFromDirectory(
            $SourceFolder,
            $DestFile,
            [System.IO.Compression.CompressionLevel]::Optimal,
            $false
        )
    } catch {
        Remove-Item -LiteralPath $DestFile -Force -ErrorAction SilentlyContinue
        throw "Ошибка архивации папки '$SourceFolder': $($_.Exception.Message)"
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Ротация старых бекапов и логов
# ─────────────────────────────────────────────────────────────────────────────
function Remove-OldBackups {
    param(
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [Parameter(Mandatory = $true)][int]$RetentionDays
    )
    if ($RetentionDays -le 0) { return }

    $cutoff = (Get-Date).AddDays(-$RetentionDays)
    $removedBackups = 0

    $subDirs = @(Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'logs' })
    foreach ($dir in $subDirs) {
        # Удаляем старые архивы и дампы (.dt, .zip, .bak, .1cd)
        $oldFiles = @(
            Get-ChildItem -LiteralPath $dir.FullName -File -ErrorAction SilentlyContinue |
            Where-Object {
                $_.LastWriteTime -lt $cutoff -and
                $_.Extension -match '^(?i)\.(dt|zip|bak|1cd)$'
            }
        )
        foreach ($f in $oldFiles) {
            try {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                Write-Log "Ротация: удалён старый бекап $($f.FullName)"
                $removedBackups++
            } catch {
                Write-Log "Ротация: не удалось удалить $($f.FullName): $($_.Exception.Message)" 'WARN'
            }
        }

        # Чистим возможные осиротевшие временные папки _tmp_* старше суток
        $staleTmp = @(
            Get-ChildItem -LiteralPath $dir.FullName -Directory -Filter '_tmp_*' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) }
        )
        foreach ($t in $staleTmp) {
            Remove-Item -LiteralPath $t.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    if ($removedBackups -gt 0) {
        Write-Log "Ротация бекапов: удалено файлов: $removedBackups"
    }

    # Ротация логов (храним минимум 30 дней или 2x RetentionDays; vss_shadow_ids.txt не трогаем)
    $logDir = Join-Path $BackupRoot 'logs'
    if (Test-Path -LiteralPath $logDir) {
        $logCutoff = (Get-Date).AddDays(-[math]::Max(30, ($RetentionDays * 2)))
        $oldLogs = @(
            Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $logCutoff }
        )
        foreach ($lf in $oldLogs) {
            Remove-Item -LiteralPath $lf.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Telegram (поддержка HTTP/HTTPS и SOCKS5/SOCKS5h прокси)
# ─────────────────────────────────────────────────────────────────────────────
function Invoke-TelegramViaCurl {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][byte[]]$BodyBytes,
        [AllowNull()][string]$ProxyUrl
    )

    $curlCandidates = @(
        (Join-Path $env:SystemRoot 'System32\curl.exe')
    )
    $cmdCurl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($cmdCurl -and $cmdCurl.Source) { $curlCandidates += $cmdCurl.Source }
    $curlExe = $curlCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
    if (-not $curlExe) {
        throw 'Не найден системный curl.exe для отправки через прокси.'
    }

    $guid = [guid]::NewGuid().ToString('N')
    $tmpBody = Join-Path ([System.IO.Path]::GetTempPath()) "tg_body_$guid.json"
    $tmpCfg  = Join-Path ([System.IO.Path]::GetTempPath()) "tg_cfg_$guid.txt"

    try {
        [System.IO.File]::WriteAllBytes($tmpBody, $BodyBytes)

        # Передаём URL и прокси через временный конфиг-файл curl (-K), чтобы токен бота
        # и логин:пароль прокси не светились в командной строке процесса.
        $escUrl  = $Url.Replace('\', '\\').Replace('"', '\"')
        $escBody = $tmpBody.Replace('\', '\\').Replace('"', '\"')
        $cfgLines = @(
            'silent',
            'show-error',
            'max-time = 30',
            'request = "POST"',
            'header = "Content-Type: application/json; charset=utf-8"',
            ('url = "{0}"' -f $escUrl),
            ('data-binary = "@{0}"' -f $escBody)
        )
        if (-not [string]::IsNullOrWhiteSpace($ProxyUrl)) {
            $escProxy = $ProxyUrl.Trim().Replace('\', '\\').Replace('"', '\"')
            $cfgLines += ('proxy = "{0}"' -f $escProxy)
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllLines($tmpCfg, $cfgLines, $utf8NoBom)

        $global:LASTEXITCODE = 0
        $rawOut = & $curlExe --config $tmpCfg 2>&1
        $outStr = ($rawOut | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) {
            throw "curl.exe код ${LASTEXITCODE}: $outStr"
        }
        $parsed = $outStr | ConvertFrom-Json
        return ($null -ne $parsed -and [bool](Get-Prop -Object $parsed -Name 'ok'))
    } finally {
        Remove-Item -LiteralPath $tmpBody -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpCfg  -Force -ErrorAction SilentlyContinue
    }
}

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

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch { }

    $url = "https://api.telegram.org/bot$botToken/sendMessage"

    $proxy = $TelegramProxy
    if ([string]::IsNullOrWhiteSpace($proxy)) {
        $cfgProxy = Get-Prop -Object $TelegramConfig -Name 'Proxy'
        if (-not [string]::IsNullOrWhiteSpace($cfgProxy)) { $proxy = $cfgProxy }
    }
    if (-not [string]::IsNullOrWhiteSpace($proxy)) {
        $proxy = $proxy.Trim()
        Write-Log "Telegram: используется прокси $(Format-SafeProxyUrl $proxy)" 'INFO'
    }

    $isSocksProxy = (-not [string]::IsNullOrWhiteSpace($proxy)) -and ($proxy -match '^(?i)socks[45]h?://')

    $proxyUriObj = $null
    $proxyPsCred = $null
    if (-not [string]::IsNullOrWhiteSpace($proxy) -and -not $isSocksProxy) {
        try {
            $proxyUriRaw = [Uri]$proxy
            if ($proxyUriRaw.UserInfo -and $proxyUriRaw.UserInfo.Contains(':')) {
                $parts = $proxyUriRaw.UserInfo -split ':', 2
                $user = [Uri]::UnescapeDataString($parts[0])
                $pass = [Uri]::UnescapeDataString($parts[1])
                $securePass = ConvertTo-SecureString $pass -AsPlainText -Force
                $proxyPsCred = New-Object System.Management.Automation.PSCredential($user, $securePass)
                $proxyUriObj = [Uri]"$($proxyUriRaw.Scheme)://$($proxyUriRaw.Host):$($proxyUriRaw.Port)"
            } else {
                $proxyUriObj = $proxyUriRaw
            }
        } catch {
            Write-Log "Telegram: некорректный URL прокси ($(Format-SafeProxyUrl $proxy)): $($_.Exception.Message)" 'WARN'
        }
    }

    $bodyObj = @{
        chat_id                  = $chatId
        text                     = $Text
        parse_mode               = 'HTML'
        disable_web_page_preview = $true
    }
    $threadId = Get-Prop -Object $TelegramConfig -Name 'ThreadId'
    if ($null -ne $threadId -and "$threadId" -ne '') {
        $bodyObj['message_thread_id'] = [int]$threadId
    }

    $bodyJson  = $bodyObj | ConvertTo-Json -Compress
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($bodyJson)

    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        try {
            $ok = $false
            if ($isSocksProxy) {
                # Invoke-RestMethod в PowerShell 5.1 не поддерживает socks5:// — отправляем через штатный curl.exe
                $ok = Invoke-TelegramViaCurl -Url $url -BodyBytes $bodyBytes -ProxyUrl $proxy
            } else {
                try {
                    $irmArgs = @{
                        Uri         = $url
                        Method      = 'Post'
                        Body        = $bodyBytes
                        ContentType = 'application/json; charset=utf-8'
                        TimeoutSec  = 30
                    }
                    if ($proxyUriObj) {
                        $irmArgs['Proxy'] = $proxyUriObj
                        if ($proxyPsCred) { $irmArgs['ProxyCredential'] = $proxyPsCred }
                    }
                    $resp = Invoke-RestMethod @irmArgs
                    $ok = ($null -ne $resp -and [bool](Get-Prop -Object $resp -Name 'ok'))
                } catch {
                    # Резервная попытка через curl.exe, если .NET HttpWebRequest споткнулся о прокси/TLS
                    Write-Log "Telegram: Invoke-RestMethod не удался ($($_.Exception.Message)), пробую curl.exe..." 'WARN'
                    $ok = Invoke-TelegramViaCurl -Url $url -BodyBytes $bodyBytes -ProxyUrl $proxy
                }
            }

            if ($ok) {
                Write-Log 'Telegram: уведомление отправлено.' 'OK'
                return $true
            }
            Write-Log "Telegram: API вернул ok=false (попытка $attempt/$MaxRetries)" 'WARN'
        } catch {
            Write-Log "Telegram: ошибка отправки (попытка $attempt/$MaxRetries): $($_.Exception.Message)" 'WARN'
        }

        if ($attempt -lt $MaxRetries) {
            Start-Sleep -Seconds (5 * $attempt)
        }
    }

    Write-Log 'Telegram: не удалось отправить уведомление после всех попыток.' 'ERROR'
    return $false
}

function Build-TelegramReport {
    param(
        [Parameter(Mandatory = $true)][object[]]$Results,
        [Parameter(Mandatory = $true)][TimeSpan]$TotalDuration,
        [bool]$IsDryRun = $false
    )

    [object[]]$successResults = @($Results | Where-Object { $_.Success })
    $successCount   = $successResults.Count
    $failCount      = $Results.Count - $successCount

    [long]$totalSize = 0
    foreach ($sr in $successResults) {
        $totalSize += [long]$sr.SizeBytes
    }

    $allOk = ($failCount -eq 0)
    $icon  = if ($allOk) { '✅' } else { '❌' }
    $title = if ($IsDryRun) {
        'Проверка конфигурации бекапа 1С (DryRun)'
    } elseif ($allOk) {
        'Бекап 1С завершён успешно'
    } else {
        'Бекап 1С завершён с ошибками'
    }

    $hostName = Escape-Html $env:COMPUTERNAME
    $lines = @(
        "$icon <b>$title</b>",
        "🖥 Сервер: <code>$hostName</code>",
        "📅 $(Get-Date -Format 'dd.MM.yyyy HH:mm')",
        "⏱ Длительность: $(Format-Duration $TotalDuration)",
        "📦 Базы: $successCount/$($Results.Count) успешно, объём: $(Format-Size $totalSize)",
        ''
    )

    foreach ($r in $Results) {
        $name = Escape-Html $r.Name
        if ($r.Success) {
            $lines += "✅ <b>$name</b> — $(Format-Size $r.SizeBytes) ($(Format-Duration $r.Duration))"
        } else {
            $err = Escape-Html $r.Error
            if ($err.Length -gt 350) { $err = $err.Substring(0, 350) + '…' }
            $lines += "❌ <b>$name</b>"
            $lines += "   <code>$err</code>"
        }
    }

    $text = $lines -join "`n"
    if ($text.Length -gt 4000) {
        $text = $text.Substring(0, 4000) + "`n`n… (отчёт сокращён, подробности в логе)"
    }
    return $text
}

# ─────────────────────────────────────────────────────────────────────────────
# Главный блок выполнения
# ─────────────────────────────────────────────────────────────────────────────
$modeSuffix = if ($DryRun) { 'DryRun' } elseif ($TestTelegram) { 'TestTg' } else { 'Prod' }
$mutex      = $null
$mutexHeld  = $false

foreach ($prefix in @('Global', 'Local')) {
    try {
        $candidateName = "$prefix\Backup-1C-$modeSuffix"
        $mutex = New-Object System.Threading.Mutex($false, $candidateName)
        try {
            $mutexHeld = $mutex.WaitOne(0, $false)
        } catch [System.Threading.AbandonedMutexException] {
            Write-Host "[WARN] Предыдущий запуск завершился аварийно (AbandonedMutex '$candidateName'). Блокировка перехвачена, продолжаю."
            $mutexHeld = $true
        }
        if (-not $mutexHeld) {
            Write-Host "Бекап уже выполняется (мьютекс '$candidateName' занят). Повторный запуск отменён."
            $mutex.Dispose()
            exit 2
        }
        break
    } catch [System.UnauthorizedAccessException] {
        if ($mutex) { try { $mutex.Dispose() } catch { }; $mutex = $null }
        continue
    } catch {
        if ($mutex) { try { $mutex.Dispose() } catch { }; $mutex = $null }
        Write-Host "[WARN] Не удалось инициализировать мьютекс ($prefix): $($_.Exception.Message)"
        break
    }
}

$config        = $null
$telegramProxy = $Proxy
$exitCode      = 1

try {
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "Файл конфигурации не найден: '$ConfigPath'. Скопируйте Backup-1C.config.json.example в Backup-1C.config.json и укажите пути к вашим базам."
    }

    $config = Read-JsonConfig -Path $ConfigPath

    $backupRoot = Get-Prop -Object $config -Name 'BackupRoot'
    if ([string]::IsNullOrWhiteSpace($backupRoot)) {
        throw 'В конфиге не задан параметр BackupRoot.'
    }
    $backupRoot = $backupRoot.Trim()

    $retentionRaw  = Get-Prop -Object $config -Name 'RetentionDays'
    $retentionDays = if ($null -ne $retentionRaw -and "$retentionRaw" -ne '') { [int]$retentionRaw } else { 21 }

    $minFreeGbRaw = Get-Prop -Object $config -Name 'MinFreeSpaceGB'
    $minFreeBytes = if ($null -ne $minFreeGbRaw -and [double]$minFreeGbRaw -gt 0) {
        [long]([double]$minFreeGbRaw * 1GB)
    } else {
        [long]1GB
    }

    $globalOneCPath = Get-Prop -Object $config -Name 'OneCPath'

    $telegramObj = Get-Prop -Object $config -Name 'Telegram'
    if ([string]::IsNullOrWhiteSpace($telegramProxy) -and $telegramObj) {
        $cfgProxy = Get-Prop -Object $telegramObj -Name 'Proxy'
        if (-not [string]::IsNullOrWhiteSpace($cfgProxy)) {
            $telegramProxy = $cfgProxy.Trim()
        }
    }

    if (-not (Test-Path -LiteralPath $backupRoot)) {
        New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
    }
    $script:LogDir = Join-Path $backupRoot 'logs'
    if (-not (Test-Path -LiteralPath $script:LogDir)) {
        New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
    }
    $script:LogFile = Join-Path $script:LogDir ('backup_{0}.log' -f (Get-Date -Format 'yyyy-MM-dd'))

    Write-Log '═══════════════════════════════════════════════════════════════'
    Write-Log "Старт бекапа 1С. Режим: $(if ($DryRun) { 'DryRun' } elseif ($TestTelegram) { 'TestTelegram' } else { 'Штатный' })"
    Write-Log "Конфигурация: $ConfigPath"
    Write-Log "Каталог бекапов: $backupRoot (хранение: $retentionDays дн.)"
    if (-not $DryRun -and -not $TestTelegram -and -not (Test-IsAdmin)) {
        Write-Log 'ВНИМАНИЕ: Скрипт запущен БЕЗ прав администратора (UAC)! Для принудительного закрытия сеансов 1С других RDP-пользователей запускайте PowerShell «От имени администратора» или через Планировщик заданий (SYSTEM).' 'WARN'
    }

    if ($TestTelegram) {
        if (-not $telegramObj) {
            throw 'В конфиге отсутствует секция Telegram.'
        }
        $testText = "🔔 <b>Тест уведомления бекапа 1С</b>`n🖥 Сервер: <code>$(Escape-Html $env:COMPUTERNAME)</code>`n📅 $(Get-Date -Format 'dd.MM.yyyy HH:mm')`nСвязь с Telegram работает корректно."
        $ok = Send-TelegramMessage -Text $testText -TelegramConfig $telegramObj -TelegramProxy $telegramProxy
        if ($ok) {
            Write-Log 'Тест Telegram завершён успешно.' 'OK'
            $exitCode = 0
        } else {
            Write-Log 'Тест Telegram завершился ошибкой.' 'ERROR'
            $exitCode = 1
        }
    } else {
        Test-DiskSpace -Path $backupRoot -MinFreeBytes $minFreeBytes

        $databasesRaw = Get-Prop -Object $config -Name 'Databases'
        [object[]]$databases = @()
        if ($null -ne $databasesRaw) {
            $databases = @($databasesRaw)
        }
        if ($databases.Count -eq 0) {
            throw 'В конфиге не задано ни одной базы в массиве Databases.'
        }

        Write-Log "Баз в расписании: $($databases.Count)"

        $safetyObj = Get-Prop -Object $config -Name 'Safety'

        # Глобальные политики управления сеансами 1С (по умолчанию: принудительно закрывать до и после бекапа)
        $globalStop1c = $true
        foreach ($srcObj in @($config, $safetyObj)) {
            $v = Get-Prop -Object $srcObj -Name 'Stop1CSessions'
            if ($null -ne $v) { $globalStop1c = [bool]$v }
        }
        $globalForceKillAll = $globalStop1c
        foreach ($srcObj in @($config, $safetyObj)) {
            $v = Get-Prop -Object $srcObj -Name 'ForceKillAll1C'
            if ($null -ne $v) { $globalForceKillAll = [bool]$v }
        }
        $closeAfterBackup = $globalStop1c
        foreach ($srcObj in @($config, $safetyObj)) {
            $v = Get-Prop -Object $srcObj -Name 'Close1CAfterBackup'
            if ($null -ne $v) { $closeAfterBackup = [bool]$v }
        }

        if (-not $DryRun -and $globalStop1c -and $globalForceKillAll) {
            Stop-All1CClientProcesses -Stage 'Перед началом бекапа'
        }

        try {
            foreach ($db in $databases) {
                $dbStart = Get-Date
                $dbName  = Get-Prop -Object $db -Name 'Name'
                if ([string]::IsNullOrWhiteSpace($dbName)) { $dbName = 'Без_имени' }

                $enabledProp = Get-Prop -Object $db -Name 'Enabled'
                if ($null -ne $enabledProp -and -not [bool]$enabledProp) {
                    Write-Log "База '$dbName' отключена (Enabled=false) — пропуск."
                    continue
                }

                $dbTypeRaw = Get-Prop -Object $db -Name 'Type'
                $dbType    = if ([string]::IsNullOrWhiteSpace($dbTypeRaw)) { 'DT' } else { $dbTypeRaw.Trim().ToUpperInvariant() }

                $safeName    = ($dbName -replace '[\\/:*?"<>|\s]+', '_').Trim('_')
                if ([string]::IsNullOrWhiteSpace($safeName)) { $safeName = 'db' }
                $dbBackupDir = Join-Path $backupRoot $safeName
                if (-not $DryRun -and -not (Test-Path -LiteralPath $dbBackupDir)) {
                    New-Item -ItemType Directory -Path $dbBackupDir -Force | Out-Null
                }

                $timestamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
                Write-Log "─── База: $dbName (тип: $dbType) ───"

                # Настройки безопасности с переопределением на уровне конкретной базы
                $useVss = $true
                foreach ($srcObj in @($config, $safetyObj, $db)) {
                    $v = Get-Prop -Object $srcObj -Name 'UseVss'
                    if ($null -ne $v) { $useVss = [bool]$v }
                }
                $allowUnsafe = $false
                foreach ($srcObj in @($config, $safetyObj, $db)) {
                    $v = Get-Prop -Object $srcObj -Name 'AllowUnsafeCopy'
                    if ($null -ne $v) { $allowUnsafe = [bool]$v }
                }
                $stop1c = $globalStop1c
                $vStop = Get-Prop -Object $db -Name 'Stop1CSessions'
                if ($null -ne $vStop) { $stop1c = [bool]$vStop }

                $forceKillAll = $globalForceKillAll
                $vFk = Get-Prop -Object $db -Name 'ForceKillAll1C'
                if ($null -ne $vFk) { $forceKillAll = [bool]$vFk }

                if ($DryRun) {
                    try {
                        $checkMsg = switch ($dbType) {
                            'DT' {
                                $exe = Get-1CExePath -DbOneCPath (Get-Prop -Object $db -Name 'OneCPath') -GlobalOneCPath $globalOneCPath
                                $srv = Get-Prop -Object $db -Name 'ServerPath'
                                if (-not [string]::IsNullOrWhiteSpace($srv)) {
                                    "Платформа: $exe | Серверная ИБ: $srv"
                                } else {
                                    $fp = Get-Prop -Object $db -Name 'FilePath'
                                    if ([string]::IsNullOrWhiteSpace($fp)) { throw 'Не задан FilePath' }
                                    $normFp = Normalize-InfobaseFolderPath -RawPath $fp
                                    if (-not (Test-Path -LiteralPath $normFp -PathType Container)) { throw "Папка базы не найдена: $normFp" }
                                    $cd = Join-Path $normFp '1Cv8.1CD'
                                    if (-not (Test-Path -LiteralPath $cd -PathType Leaf)) { throw "Файл 1Cv8.1CD не найден в '$normFp'" }
                                    $sz = Get-FolderSizeBytes -Path $normFp
                                    "Платформа: $exe | База: $normFp ($(Format-Size $sz)) | Stop1CSessions=$stop1c | ForceKillAll1C=$forceKillAll"
                                }
                            }
                            'FILE' {
                                $fp = Get-Prop -Object $db -Name 'FilePath'
                                if ([string]::IsNullOrWhiteSpace($fp) -or -not (Test-Path -LiteralPath $fp)) { throw "Путь не найден: $fp" }
                                "Путь: $fp | UseVss=$useVss"
                            }
                            'SQL' {
                                $sqlDb = Get-Prop -Object $db -Name 'DbName'
                                if ([string]::IsNullOrWhiteSpace($sqlDb)) { throw 'Не задан DbName' }
                                $sqlCfg = Get-Prop -Object $config -Name 'SqlServer'
                                $srvName = if ($sqlCfg) { Get-Prop -Object $sqlCfg -Name 'Server' } else { '' }
                                if ([string]::IsNullOrWhiteSpace($srvName)) { throw 'Не задан SqlServer.Server' }
                                "SQL база [$sqlDb] на '$srvName'"
                            }
                            default {
                                throw "Неизвестный тип базы '$dbType' (поддерживаются: DT, File, SQL)"
                            }
                        }

                        Write-Log "DryRun OK: $checkMsg" 'OK'
                        $script:Results += [PSCustomObject]@{
                            Name      = $dbName
                            Success   = $true
                            SizeBytes = [long]0
                            Duration  = (Get-Date) - $dbStart
                            Error     = ''
                            File      = ''
                        }
                    } catch {
                        Write-Log "DryRun ОШИБКА ($dbName): $($_.Exception.Message)" 'ERROR'
                        $script:Results += [PSCustomObject]@{
                            Name      = $dbName
                            Success   = $false
                            SizeBytes = [long]0
                            Duration  = (Get-Date) - $dbStart
                            Error     = $_.Exception.Message
                            File      = ''
                        }
                    }
                    continue
                }

                try {
                    $result = switch ($dbType) {
                        'DT' {
                            Backup-DtDatabase `
                                -DbConfig $db `
                                -BackupDir $dbBackupDir `
                                -LogDir $script:LogDir `
                                -SafeDbName $safeName `
                                -Timestamp $timestamp `
                                -GlobalOneCPath $globalOneCPath `
                                -Stop1CSessions $stop1c `
                                -ForceKillAll1C $forceKillAll `
                                -MinFreeBytes $minFreeBytes
                        }
                        'FILE' {
                            Backup-FileDatabase `
                                -DbConfig $db `
                                -BackupRoot $backupRoot `
                                -BackupDir $dbBackupDir `
                                -Timestamp $timestamp `
                                -UseVss $useVss `
                                -AllowUnsafeCopy $allowUnsafe
                        }
                        'SQL' {
                            Backup-SqlDatabase `
                                -DbConfig $db `
                                -SqlConfig (Get-Prop -Object $config -Name 'SqlServer') `
                                -BackupDir $dbBackupDir `
                                -Timestamp $timestamp
                        }
                        default {
                            throw "Неизвестный тип базы '$dbType' (поддерживаются: DT, File, SQL)"
                        }
                    }

                    if ($result -is [array]) { $result = $result[-1] }
                    $duration = (Get-Date) - $dbStart
                    Write-Log "УСПЕХ: $dbName — $(Format-Size $result.SizeBytes), $(Format-Duration $duration), файл: $($result.File)" 'OK'
                    $script:Results += [PSCustomObject]@{
                        Name      = $dbName
                        Success   = $true
                        SizeBytes = [long]$result.SizeBytes
                        Duration  = $duration
                        Error     = ''
                        File      = $result.File
                    }
                } catch {
                    $duration = (Get-Date) - $dbStart
                    Write-Log "ОШИБКА: $dbName — $($_.Exception.Message)" 'ERROR'
                    $script:Results += [PSCustomObject]@{
                        Name      = $dbName
                        Success   = $false
                        SizeBytes = [long]0
                        Duration  = $duration
                        Error     = $_.Exception.Message
                        File      = ''
                    }
                }
            }
        } finally {
            # Принудительное закрытие всех клиентских процессов 1С после завершения бекапа, чтобы не оставались висеть до утра
            if (-not $DryRun -and $closeAfterBackup) {
                Stop-All1CClientProcesses -Stage 'После выполнения бекапа'
            }
        }

        if (-not $DryRun) {
            Remove-OldBackups -BackupRoot $backupRoot -RetentionDays $retentionDays
            Remove-StaleShadowCopies -BackupRoot $backupRoot
        }

        $totalDuration  = (Get-Date) - $script:StartTime
        [object[]]$successResults = @($script:Results | Where-Object { $_.Success })
        $successCount   = $successResults.Count

        Write-Log '═══════════════════════════════════════════════════════════════'
        Write-Log "Итог: $successCount/$($script:Results.Count) успешно, общая длительность: $(Format-Duration $totalDuration)"

        if (-not $NoTelegram -and -not $DryRun -and $telegramObj -and $script:Results.Count -gt 0) {
            $report = Build-TelegramReport -Results $script:Results -TotalDuration $totalDuration -IsDryRun $false
            Send-TelegramMessage -Text $report -TelegramConfig $telegramObj -TelegramProxy $telegramProxy | Out-Null
        } elseif ($NoTelegram) {
            Write-Log 'Telegram: отправка отключена ключом -NoTelegram.'
        }

        $exitCode = if ($successCount -eq $script:Results.Count) { 0 } else { 1 }
    }

} catch {
    Write-Log "КРИТИЧЕСКАЯ ОШИБКА: $($_.Exception.Message)" 'ERROR'
    if ($_.ScriptStackTrace) {
        Write-Log $_.ScriptStackTrace 'ERROR'
    }

    try {
        $tgCrit = if ($config) { Get-Prop -Object $config -Name 'Telegram' } else { $null }
        if ($tgCrit -and -not $NoTelegram -and -not $DryRun) {
            $critText = "❌ <b>Критическая ошибка бекапа 1С</b>`n🖥 Сервер: <code>$(Escape-Html $env:COMPUTERNAME)</code>`n📅 $(Get-Date -Format 'dd.MM.yyyy HH:mm')`n<code>$(Escape-Html $_.Exception.Message)</code>"
            Send-TelegramMessage -Text $critText -TelegramConfig $tgCrit -TelegramProxy $telegramProxy | Out-Null
        }
    } catch { }

    $exitCode = 1
} finally {
    if ($mutex) {
        if ($mutexHeld) {
            try { $mutex.ReleaseMutex() } catch { }
        }
        try { $mutex.Dispose() } catch { }
    }
}

exit $exitCode
