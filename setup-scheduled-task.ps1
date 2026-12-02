<#
.SYNOPSIS
    Создаёт задание Планировщика задач Windows для ежедневного бекапа 1С.

.DESCRIPTION
    Регистрирует задачу "Backup-1C" с ежедневным запуском (по умолчанию в 02:00).
    Задача запускает Backup-1C.ps1 через powershell.exe с параметрами -ExecutionPolicy Bypass.

    Запуск от имени администратора PowerShell.

.PARAMETER TaskName
    Имя задачи в Планировщике. По умолчанию "Backup-1C".

.PARAMETER Time
    Время ежедневного запуска (формат HH:mm). По умолчанию "02:00".

.PARAMETER ScriptPath
    Путь к Backup-1C.ps1. По умолчанию — рядом с этим скриптом.

.PARAMETER ConfigPath
    Путь к конфигу. По умолчанию — Backup-1C.config.json рядом со скриптом.

.PARAMETER Proxy
    Прокси для Telegram, например http://127.0.0.1:1080 или socks5://127.0.0.1:1080.
    Передается в Backup-1C.ps1 при запуске задачи. В России без прокси
    api.telegram.org не доступен. Если не указан — берётся из конфига (Telegram.Proxy).

.PARAMETER RunAsUser
    Учётная запись для запуска задачи. Если не указана — SYSTEM.
    Рекомендуется отдельная учётная запись с правами на чтение 1С и запись в папку бекапов.

.EXAMPLE
    .\setup-scheduled-task.ps1
    Создать задачу с параметрами по умолчанию.

.EXAMPLE
    .\setup-scheduled-task.ps1 -Time "03:30" -RunAsUser "DOMAIN\BackupUser"
    Создать задачу на 03:30 от имени DOMAIN\BackupUser.

.NOTES
    После создания проверьте задачу: Планировщик задач → Библиотека → Backup-1C.
    Убедитесь, что в свойствах задачи включён параметр "Выполнять независимо от регистрации пользователя".
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$TaskName = 'Backup-1C',
    [string]$Time = '02:00',
    [string]$ScriptPath = (Join-Path $PSScriptRoot 'Backup-1C.ps1'),
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'Backup-1C.config.json'),
    [string]$Proxy,
    [string]$RunAsUser = $null
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Проверка прав администратора
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Запустите PowerShell от имени администратора.'
}

if (-not (Test-Path -LiteralPath $ScriptPath)) { throw "Скрипт не найден: $ScriptPath" }
if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Конфиг не найден: $ConfigPath" }

$taskTime = [datetime]::ParseExact($Time, 'HH:mm', $null)

# Действие: powershell.exe -NoProfile -ExecutionPolicy Bypass -File "..." -ConfigPath "..."
$arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`" -ConfigPath `"$ConfigPath`""
if ($Proxy) {
    $arguments += " -Proxy `"$Proxy`""
}$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments

# Триггер: ежедневно в заданное время
$trigger = New-ScheduledTaskTrigger -Daily -At $taskTime

# Настройки: повтор при сбое, тайм-аут, не запускать при питании от батареи (для сервера не критично)
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 10) `
    -ExecutionTimeLimit (New-TimeSpan -Hours 6) `
    -MultipleInstances IgnoreNew

# Принципал (учётная запись)
if ($RunAsUser) {
    $principalObj = New-ScheduledTaskPrincipal -UserId $RunAsUser -LogonType Password -RunLevel Limited
    Write-Host "Задача будет запущена от имени: $RunAsUser" -ForegroundColor Cyan
    Write-Host 'Введите пароль учётной записи при запросе.' -ForegroundColor Yellow
} else {
    $principalObj = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Write-Host 'Задача будет запущена от имени SYSTEM.' -ForegroundColor Cyan
    Write-Host 'Если бекап не работает из-за прав доступа — укажите -RunAsUser с нужной учётной записью.' -ForegroundColor Yellow
}

# Регистрация задачи
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principalObj -Description 'Ежедневный бекап баз 1С с уведомлением в Telegram' -Force | Out-Null

Write-Host ''
Write-Host "✅ Задача '$TaskName' создана. Ежедневно в $Time" -ForegroundColor Green
Write-Host "   Скрипт: $ScriptPath"
Write-Host "   Конфиг: $ConfigPath"
if ($Proxy) { Write-Host "   Прокси: $Proxy" } else { Write-Host "   Прокси: из конфига (Telegram.Proxy)" }
Write-Host ''
Write-Host 'Проверка: откройте Планировщик задач → Библиотека → Backup-1C' -ForegroundColor Gray
Write-Host 'Ручной запуск: Start-ScheduledTask -TaskName Backup-1C' -ForegroundColor Gray
