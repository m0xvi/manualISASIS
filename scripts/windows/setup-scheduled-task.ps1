<#
.SYNOPSIS
    Регистрирует задание Планировщика задач Windows для ежедневного тихого бекапа 1С (Backup-1C.ps1).

.DESCRIPTION
    Создаёт задачу "Backup-1C" с ежедневным запуском в неинтерактивном скрытом режиме
    (-NonInteractive -WindowStyle Hidden), наивысшими правами (-RunLevel Highest),
    лимитом времени выполнения и повторами при сетевых/временных сбоях.

    ВАЖНО ПО УЧЁТНОЙ ЗАПИСИ:
      - Если на сервере программная лицензия 1С лежит в C:\ProgramData\1C\licenses
        (привязана к компьютеру) — задача от имени SYSTEM обычно получает лицензию без проблем.
      - Если лицензия 1С пользовательская или сетевой ключ HASP не виден под SYSTEM —
        укажите -RunAsUser "DOMAIN\svc-1c-backup" (или локального администратора сервера).
        Скрипт безопасно запросит пароль учётной записи при регистрации задачи.

.PARAMETER TaskName
    Имя задачи в Планировщике. По умолчанию "Backup-1C".

.PARAMETER Time
    Время ежедневного запуска в формате HH:mm. По умолчанию "02:00".

.PARAMETER ScriptPath
    Путь к Backup-1C.ps1. По умолчанию — рядом с этим установщиком.

.PARAMETER ConfigPath
    Путь к Backup-1C.config.json. По умолчанию — рядом с этим установщиком.

.PARAMETER Proxy
    Необязательное переопределение прокси для Telegram (если не задан — берётся из Telegram.Proxy в конфиге).

.PARAMETER RunAsUser
    Учётная запись для запуска задачи (например, "SERVER\Admin1C" или "DOMAIN\svc-1c-backup").
    Если не указана — используется NT AUTHORITY\SYSTEM.

.PARAMETER RunAsPassword
    Пароль для RunAsUser (SecureString). Если RunAsUser указан, а RunAsPassword нет — пароль запрашивается интерактивно.

.PARAMETER MaxDurationHours
    Максимальное время работы задачи до принудительной остановки Планировщиком (по умолчанию 6 часов).

.EXAMPLE
    .\setup-scheduled-task.ps1 -Time "02:00"

.EXAMPLE
    .\setup-scheduled-task.ps1 -Time "02:00" -RunAsUser "$env:COMPUTERNAME\Administrator"
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$TaskName = 'Backup-1C',
    [string]$Time = '02:00',
    [string]$ScriptPath = (Join-Path $PSScriptRoot 'Backup-1C.ps1'),
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'Backup-1C.config.json'),
    [string]$Proxy = '',
    [string]$RunAsUser = '',
    [SecureString]$RunAsPassword = $null,
    [int]$MaxDurationHours = 6
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$currentIdentity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal($currentIdentity)
if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Запустите PowerShell от имени администратора.'
}

if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
    throw "Скрипт не найден: $ScriptPath"
}
if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    throw "Конфиг не найден: $ConfigPath (сначала скопируйте Backup-1C.config.json.example в Backup-1C.config.json)"
}

$resolvedScript = (Resolve-Path -LiteralPath $ScriptPath).Path
$resolvedConfig = (Resolve-Path -LiteralPath $ConfigPath).Path
$workDir        = Split-Path -Parent $resolvedScript
$taskTime       = [datetime]::ParseExact($Time, 'HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
$psExe          = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$argList = @(
    '-NoProfile',
    '-NonInteractive',
    '-WindowStyle', 'Hidden',
    '-ExecutionPolicy', 'Bypass',
    '-File', "`"$resolvedScript`"",
    '-ConfigPath', "`"$resolvedConfig`""
)
if (-not [string]::IsNullOrWhiteSpace($Proxy)) {
    $argList += @('-Proxy', "`"$Proxy`"")
}
$arguments = $argList -join ' '

$action  = New-ScheduledTaskAction -Execute $psExe -Argument $arguments -WorkingDirectory $workDir
$trigger = New-ScheduledTaskTrigger -Daily -At $taskTime

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -WakeToRun `
    -RestartCount 2 `
    -RestartInterval (New-TimeSpan -Minutes 10) `
    -ExecutionTimeLimit (New-TimeSpan -Hours $MaxDurationHours) `
    -MultipleInstances IgnoreNew

$description = 'Ежедневный тихий бекап баз 1С (.dt.zip) через DESIGNER /DumpIB с отчётом в Telegram'

if (-not [string]::IsNullOrWhiteSpace($RunAsUser)) {
    if ($null -eq $RunAsPassword) {
        $RunAsPassword = Read-Host -Prompt "Введите пароль учётной записи '$RunAsUser'" -AsSecureString
    }
    $bstr = [IntPtr]::Zero
    try {
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($RunAsPassword)
        $plainPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        if ([string]::IsNullOrEmpty($plainPassword)) {
            throw "Пароль для учётной записи '$RunAsUser' не может быть пустым."
        }
        Register-ScheduledTask `
            -TaskName $TaskName `
            -Action $action `
            -Trigger $trigger `
            -Settings $settings `
            -User $RunAsUser `
            -Password $plainPassword `
            -RunLevel Highest `
            -Description $description `
            -Force | Out-Null
    } finally {
        if ($bstr -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
    Write-Host "Задача '$TaskName' зарегистрирована от имени '$RunAsUser' (RunLevel=Highest, неинтерактивный режим)." -ForegroundColor Green
} else {
    $principalObj = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $action `
        -Trigger $trigger `
        -Settings $settings `
        -Principal $principalObj `
        -Description $description `
        -Force | Out-Null
    Write-Host "Задача '$TaskName' зарегистрирована от имени NT AUTHORITY\SYSTEM (RunLevel=Highest)." -ForegroundColor Green
    Write-Host 'Примечание: если при ночном запуске в логе 1С появится «Не обнаружена лицензия», перерегистрируйте задачу с -RunAsUser под учёткой администратора, у которой видна лицензия 1С.' -ForegroundColor Yellow
}

Write-Host ''
Write-Host "Расписание: ежедневно в $Time (лимит ${MaxDurationHours} ч)"
Write-Host "Скрипт:     $resolvedScript"
Write-Host "Конфиг:     $resolvedConfig"
Write-Host ''
Write-Host "Тестовый запуск задачи прямо сейчас: Start-ScheduledTask -TaskName '$TaskName'" -ForegroundColor Cyan
