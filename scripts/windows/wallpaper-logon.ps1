#Requires -Version 5.1
<#
.SYNOPSIS
    Обои «фон администратора + метрики этого ПК» для доменных пользователей.

.DESCRIPTION
    Запускается GPO Logon-скриптом при входе пользователя (Windows PowerShell 5.1):
      1. читает базовые обои администратора из SYSVOL (-BaseWallpaper);
      2. собирает данные компьютера и сеанса: Boot Time, Host Name, IP Address,
         Logon Domain, Logon Server, OS Version, User Name;
      3. рисует их полупрозрачной панелью поверх базового фона (System.Drawing);
      4. сохраняет результат в %LOCALAPPDATA%\Wallpaper\wallpaper-<ПК>.jpg —
         путь внутри профиля пользователя, чтобы не «залипала» чужая картинка
         (см. manuals/windows/bginfo-gpo-wallpaper.md, причина 1);
      5. чистит кэш обоев Windows и применяет картинку через SystemParametersInfo.

    Если SYSVOL недоступен — панель рисуется на чёрном фоне 1920x1080.
    Журнал: %LOCALAPPDATA%\Wallpaper\last-run.log (успех и ошибки).

.PARAMETER BaseWallpaper
    UNC-путь к базовым обоям администратора. По умолчанию:
    \\<FQDN домена>\SYSVOL\<FQDN домена>\wallpaper\base.jpg

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "\\example.local\SYSVOL\example.local\scripts\wallpaper-logon.ps1"
#>
[CmdletBinding()]
param(
    [string]$BaseWallpaper = ''
)

$ErrorActionPreference = 'Stop'

# Лог-файл известен заранее — пишем в него и при ошибке, и при успехе.
$OutDir   = Join-Path $env:LOCALAPPDATA 'Wallpaper'
$LogFile  = Join-Path $OutDir 'last-run.log'
$OutFile  = Join-Path $OutDir ('wallpaper-{0}.jpg' -f $env:COMPUTERNAME)

function Write-WallpaperLog {
    param([string]$Message)
    if (-not (Test-Path -LiteralPath $OutDir)) {
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    }
    Add-Content -LiteralPath $LogFile -Value ('{0}  {1}' -f (Get-Date -Format 'dd.MM.yyyy HH:mm:ss'), $Message) -Encoding UTF8
}

try {

    # Каталог результата обязан существовать ДО Save: GDI+ падает с
    # «В GDI+ возникла ошибка общего вида», если каталога ещё нет
    # (на первой машине его нет — логгер создавал его только после сохранения).
    if (-not (Test-Path -LiteralPath $OutDir)) {
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    }

    # =====================================================================
    # 1. Метрики ПК и сеанса
    # =====================================================================
    $os = Get-CimInstance -ClassName Win32_OperatingSystem

    $bootTime = $os.LastBootUpTime.ToString('dd.MM.yyyy HH:mm')

    $ipList = @(
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
            Select-Object -ExpandProperty IPAddress
    )
    if ($ipList.Count -eq 0) { $ipList = @('(нет адреса)') }

    $ver    = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $osName = $ver.ProductName
    if (-not $osName) { $osName = ($os.Caption -replace '^Microsoft\s+', '') }
    # Windows 11 (апгрейд с 10): ProductName часто остаётся «Windows 10 …»
    if ($osName -like 'Windows 10*' -and [int]$ver.CurrentBuildNumber -ge 22000) {
        $osName = $osName -replace '^Windows 10', 'Windows 11'
    }

    # LOGONSERVER задаётся только при доменном входе
    if ($env:LOGONSERVER) {
        $logonServer = $env:LOGONSERVER.TrimStart('\')
        $logonDomain = if ($env:USERDOMAIN) { $env:USERDOMAIN } else { '-' }
    } else {
        $logonServer = $env:COMPUTERNAME
        $logonDomain = if ($env:USERDOMAIN) { '{0} (локальный вход)' -f $env:USERDOMAIN } else { '-' }
    }

    $rows = @(
        [pscustomobject]@{ Label = 'Boot Time:';    Values = @($bootTime) }
        [pscustomobject]@{ Label = 'Host Name:';    Values = @($env:COMPUTERNAME) }
        [pscustomobject]@{ Label = 'IP Address:';   Values = $ipList }
        [pscustomobject]@{ Label = 'Logon Domain:'; Values = @($logonDomain) }
        [pscustomobject]@{ Label = 'Logon Server:'; Values = @($logonServer) }
        [pscustomobject]@{ Label = 'OS Version:';   Values = @($osName) }
        [pscustomobject]@{ Label = 'User Name:';    Values = @($env:USERNAME) }
    )

    # =====================================================================
    # 2. Рендер: базовый фон + панель с метриками
    # =====================================================================
    Add-Type -AssemblyName System.Drawing

    if (-not $BaseWallpaper) {
        $dom = (Get-CimInstance -ClassName Win32_ComputerSystem).Domain
        $BaseWallpaper = "\\$dom\SYSVOL\$dom\wallpaper\base.jpg"
    }

    $src = $null
    if (Test-Path -LiteralPath $BaseWallpaper -ErrorAction SilentlyContinue) {
        try { $src = [System.Drawing.Image]::FromFile($BaseWallpaper) } catch { $src = $null }
    }
    if ($src) { $w = $src.Width; $h = $src.Height } else { $w = 1920; $h = 1080 }

    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $g   = [System.Drawing.Graphics]::FromImage($bmp)
    $g.PageUnit          = [System.Drawing.GraphicsUnit]::Pixel
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    if ($src) { $g.DrawImage($src, 0, 0, $w, $h) } else { $g.Clear([System.Drawing.Color]::Black) }

    # Размеры заданы под 1080p и масштабируются по высоте base.jpg,
    # чтобы на 2K/4K картинке текст выглядел так же.
    # Блок данных: после уменьшения вдвое слегка увеличен по запросу —
    # шрифт 14 px (было 11), отступы и интерлиньяж пропорционально.
    $scale    = $h / 1080.0
    $fontSize = [Math]::Max(8,  [int](14 * $scale))
    $padX     = [Math]::Max(4,  [int](20 * $scale))
    $padY     = [Math]::Max(4,  [int](18 * $scale))
    $colGap   = [Math]::Max(8,  [int](32 * $scale))
    $lineH    = [Math]::Max(8,  [int](22 * $scale))
    $rowGap   = [Math]::Max(2,  [int](5 * $scale))

    $labelFont = New-Object System.Drawing.Font('Segoe UI', $fontSize, [System.Drawing.FontStyle]::Bold,    [System.Drawing.GraphicsUnit]::Pixel)
    $valueFont = New-Object System.Drawing.Font('Segoe UI', $fontSize, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)

    # Ширины колонок — по самому длинному значению
    $labelW = 0.0
    $valueW = 0.0
    foreach ($r in $rows) {
        $labelW = [Math]::Max($labelW, $g.MeasureString($r.Label, $labelFont).Width)
        foreach ($v in $r.Values) { $valueW = [Math]::Max($valueW, $g.MeasureString([string]$v, $valueFont).Width) }
    }

    $lines = 0
    foreach ($r in $rows) { $lines += $r.Values.Count }
    $panelW = [int]($padX * 2 + $labelW + $colGap + $valueW)
    $panelH = [int]($padY * 2 + $lines * $lineH + ($rows.Count - 1) * $rowGap)

    # Позиция панели — левый нижний угол экрана (правее столбца иконок, как в ТЗ).
    # Целевая точка задаётся в экранных координатах и переводится в координаты
    # base.jpg по правилу стиля Fill (масштаб покрытия + центральная обрезка):
    # место панели одинаково при любом разрешении картинки и экрана.
    $scrW = 1920
    $scrH = 1080
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $scrW = $bounds.Width
        $scrH = $bounds.Height
    } catch { }
    $fill   = [Math]::Max($scrW / $w, $scrH / $h)                 # масштаб Fill
    $offX   = ($w * $fill - $scrW) / 2                            # обрезка по горизонтали
    $offY   = ($h * $fill - $scrH) / 2                            # обрезка по вертикали
    $panelX = [int](([int]($scrW * 0.10) + $offX) / $fill)        # левый край: 10% ширины экрана (сдвиг вправо)
    $panelY = [int]((($scrH - [int]($scrH * 0.07)) + $offY) / $fill) - $panelH  # низ панели: 7% от низа
    if ($panelX -lt 0) { $panelX = 0 }
    if ($panelY -lt 0) { $panelY = 0 }

    $labelX = $panelX + $padX
    $valueX = $labelX + [int]$labelW + $colGap

    $panelBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(160, 0, 0, 0))
    $g.FillRectangle($panelBrush, $panelX, $panelY, $panelW, $panelH)

    $white = [System.Drawing.Brushes]::White
    $y = $panelY + $padY
    foreach ($r in $rows) {
        $g.DrawString($r.Label, $labelFont, $white, $labelX, $y)
        $vy = $y
        foreach ($v in $r.Values) {
            $g.DrawString([string]$v, $valueFont, $white, $valueX, $vy)
            $vy += $lineH
        }
        $y = $vy + $rowGap
    }

    $g.Dispose()

    # =====================================================================
    # 3. Сохранение (JPEG quality 92)
    # =====================================================================
    $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }

    # Файл прошлого запуска: может быть открыт другим процессом или read-only
    if (Test-Path -LiteralPath $OutFile) {
        Remove-Item -LiteralPath $OutFile -Force
    }

    try {
        if ($codec) {
            $enc = New-Object System.Drawing.Imaging.EncoderParameters(1)
            $enc.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]92)
            $bmp.Save($OutFile, $codec, $enc)
        } else {
            $bmp.Save($OutFile)
        }
    } catch {
        # Второй шанс без EncoderParameters — часть сборок GDI+ падает именно на них
        $bmp.Save($OutFile)
    }
    $bmp.Dispose()
    if ($src) { $src.Dispose() }
    $labelFont.Dispose()
    $valueFont.Dispose()
    $panelBrush.Dispose()

    # =====================================================================
    # 4. Применение к рабочему столу текущего пользователя
    # =====================================================================
    # Windows перечитывает источник обоев только при смене пути, поэтому
    # чистим кэш и применяем принудительно (см. bginfo-gpo-wallpaper.md, раздел 4).
    $themes = Join-Path $env:APPDATA 'Microsoft\Windows\Themes'
    Remove-Item (Join-Path $themes 'TranscodedWallpaper') -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $themes 'CachedFiles\*')       -Force -ErrorAction SilentlyContinue

    Set-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name Wallpaper      -Value $OutFile
    Set-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name WallpaperStyle -Value '10'  # Fill
    Set-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name TileWallpaper  -Value '0'

    if (-not ('Wallpaper.Native' -as [type])) {
        Add-Type -Namespace Wallpaper -Name Native -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
public static extern bool SystemParametersInfo(int uAction, int uParam, string lpvParam, int fuWinIni);
'@
    }
    # 0x0014 = SPI_SETDESKWALLPAPER; 3 = SPIF_UPDATEINIFILE | SPIF_SENDCHANGE
    [void][Wallpaper.Native]::SystemParametersInfo(0x0014, 0, $OutFile, 3)

    Write-WallpaperLog ('OK  {0}' -f $OutFile)
}
catch {
    $msg = $_.Exception.Message
    if ($_.Exception.InnerException) { $msg += ' | inner: ' + $_.Exception.InnerException.Message }
    Write-WallpaperLog ('ERROR  {0}  [файл: {1}]: {2}' -f $msg, $OutFile, $_.ScriptStackTrace)
    exit 1
}
