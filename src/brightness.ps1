#Requires -Version 5.1
<#
  brightness.ps1 - 低亮投屏用的原生亮度控制（不叠任何覆盖窗口）

  为什么不用 settings put system screen_brightness：
    这台 Meizu 20 Pro（Android 16）上，直接写 Settings.System 的值**不会**改变实际输出亮度
    （实测写 0 后 dumpsys display 的 mScreenBrightness 仍是 1.0），
    只有走 DisplayManager 的 `cmd display set-brightness <0..1>` 才会真正压下去（1.0 -> 0.0）。
    所以主路径是 cmd display，settings 写入只作为老设备的兜底。

  2026-12 修复「还原亮度不生效」，实测出两条硬规律（都在这台机器上复现过）：
    1) 屏幕熄灭（dumpsys display 里 state OFF）时写亮度**完全不生效**，值会停在 0.0；
       断开投屏时手机往往已经锁屏 → 还原被系统丢掉 → 下次亮屏就是最暗档，看着像全黑。
       所以任何读写之前先确认屏幕是亮的，灭了就 KEYCODE_WAKEUP（只点亮，不滑动解锁）。
    2) 开着自动亮度（screen_brightness_mode=1）时，cmd display 写的值会被自动亮度
       在 1 秒内按环境光覆盖回去（实测写 0.9 后读回 0.0）。
       所以压暗/还原都要先切手动（mode=0），做完再按原记录恢复模式。
    3) 亮度是从 0 慢慢爬到目标值的（ramp ≈0.087/秒），写完立刻读会读到中间值，
       校验要等 1 秒以上，判据用「>0.05 即认为不是全黑」而不是精确相等。

  为什么要唤醒而不是干等：
    没有「屏幕亮起」事件可监听，脚本也不可能常驻轮询手机屏幕；唤醒一次并立即还原，
    是这个无守护进程的场景下唯一可靠的时机。

  被 scrcpy-gui.ps1 以 dot-source 方式加载，也可单独排查：
     powershell -File brightness.ps1 -Status
     powershell -File brightness.ps1 -Apply
     powershell -File brightness.ps1 -Restore
#>

param(
    [switch]$Status,
    [switch]$Apply,
    [switch]$Restore,
    [string]$Serial,
    [string]$AdbExe,
    [string]$ConfigDir
)

$script:adb = if ($AdbExe) { $AdbExe } else { Join-Path $PSScriptRoot 'adb.exe' }
$script:configDir = if ($ConfigDir) { $ConfigDir } elseif ($env:SCRCPY_DATA_DIR) { $env:SCRCPY_DATA_DIR } else { $PSScriptRoot }
$script:sessionFile = Join-Path $script:configDir 'brightness-session.json'

function Get-OnlineSerials {
    $list = @()
    foreach ($line in (& $script:adb devices 2>$null)) {
        if ($line -match '^\s*(\S+)\s+device\b') { $list += $Matches[1] }
    }
    return $list
}

function Get-AnySerial {
    param([string]$Prefer)
    # 无线调试的端口每次开关都会变，记录的 serial 很可能已经不在线，
    # 这时要退回「当前任意一台在线设备」，否则还原会静默失败。
    $all = Get-OnlineSerials
    if ($Prefer) { foreach ($s in $all) { if ($s -eq $Prefer) { return $Prefer } } }
    if ($all.Count -gt 0) { return $all[0] }
    return ''
}

# dumpsys display 里第一处 mScreenBrightness 才是主屏的实际输出亮度（0..1）
function Get-AppliedBrightness {
    param([string]$Device)
    if (-not $Device) { return $null }
    $text = ((& $script:adb -s $Device shell 'dumpsys display' 2>&1) -join "`n")
    $m = [regex]::Match($text, 'mScreenBrightness=([0-9.]+)')
    if (-not $m.Success) { return $null }
    return [double]$m.Groups[1].Value
}

function Get-ScreenState {
    param([string]$Device)
    if (-not $Device) { return '' }
    $text = ((& $script:adb -s $Device shell 'dumpsys display' 2>&1) -join "`n")
    $m = [regex]::Match($text, 'state (ON|OFF)')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

# 屏幕灭着写亮度会被系统直接丢弃，先点亮（只唤醒，不滑动解锁、不碰用户数据）
function Enable-Screen {
    param([string]$Device)
    if (-not $Device) { return $false }
    if ((Get-ScreenState -Device $Device) -eq 'ON') { return $true }
    for ($i = 0; $i -lt 2; $i++) {
        & $script:adb -s $Device shell 'input keyevent KEYCODE_WAKEUP' 2>&1 | Out-Null
        Start-Sleep -Milliseconds 800
        if ((Get-ScreenState -Device $Device) -eq 'ON') { return $true }
    }
    return $false
}

function Get-BrightnessValue {
    param([string]$Device)
    if (-not $Device) { return $null }
    $mode  = ((& $script:adb -s $Device shell 'settings get system screen_brightness_mode' 2>&1) -join '').Trim()
    $value = ((& $script:adb -s $Device shell 'settings get system screen_brightness' 2>&1) -join '').Trim()
    if ($mode -notmatch '^[01]$' -or $value -notmatch '^\d+$') { return $null }
    return [pscustomobject]@{
        mode    = [int]$mode
        value   = [int]$value
        applied = (Get-AppliedBrightness -Device $Device)
    }
}

function Save-BrightnessSession {
    param([string]$Device)
    $cur = Get-BrightnessValue -Device $Device
    if (-not $cur) { return $false }
    # 读不到实际值就按满亮还原；已经处于极低亮度说明没有可信的还原点，跳过（避免还原成黑的）
    if ($null -eq $cur.applied) { $cur.applied = 1.0 }
    if ([double]$cur.applied -le 0.05) { return $false }
    $obj = [ordered]@{
        serial  = $Device
        mode    = $cur.mode
        value   = $cur.value
        applied = [string]([double]$cur.applied)          # 0..1，还原时用它
        saved   = (Get-Date -Format 's')
        note    = '断开投屏时按这里还原；若本文件残留说明上次异常退出，下次启动会自动还原'
    }
    try {
        [System.IO.File]::WriteAllText($script:sessionFile, ($obj | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

function Set-DisplayBrightness {
    param([string]$Device, [double]$Ratio)
    if ($Ratio -lt 0) { $Ratio = 0 }
    if ($Ratio -gt 1) { $Ratio = 1 }
    $arg = $Ratio.ToString('0.0000', [System.Globalization.CultureInfo]::InvariantCulture)
    $out = (& $script:adb -s $Device shell "cmd display set-brightness $arg" 2>&1) -join ' '
    if ($out -match 'Error|Unknown|Exception|not found') { return $false }
    return $true
}

function Set-BrightnessMode {
    param([string]$Device, [int]$Mode)
    & $script:adb -s $Device shell ("settings put system screen_brightness_mode " + $Mode) 2>&1 | Out-Null
}

function Set-BrightnessSetting {
    param([string]$Device, [int]$Value)
    & $script:adb -s $Device shell ("settings put system screen_brightness " + $Value) 2>&1 | Out-Null
}

function Apply-DimBrightness {
    param([string]$Device)
    if (-not $Device) { return $false }
    # 屏灭时怎么写都无效；自动亮度开着会把刚写的值一秒内改回去 —— 两个坑都要先绕开
    [void](Enable-Screen -Device $Device)
    Set-BrightnessMode -Device $Device -Mode 0
    Start-Sleep -Milliseconds 300
    for ($i = 0; $i -lt 4; $i++) {
        [void](Set-DisplayBrightness -Device $Device -Ratio 0.0)
        Start-Sleep -Milliseconds 900
        $applied = Get-AppliedBrightness -Device $Device
        if ($null -ne $applied -and $applied -le 0.05) { return $true }
    }
    # 兜底：没有 cmd display 的老设备，只能写 Settings.System
    Set-BrightnessSetting -Device $Device -Value 0
    Start-Sleep -Milliseconds 900
    $applied2 = Get-AppliedBrightness -Device $Device
    return ($null -ne $applied2 -and $applied2 -le 0.05)
}

function Restore-Brightness {
    # 返回 $true = 已还原（会话文件已删除）
    #      $false = 没做或没做成（没记录 / 手机不在线 / 写不进去），会话文件保留，下次再试
    $serial = ''
    $mode = $null
    $value = $null
    $applied = $null
    if (Test-Path $script:sessionFile) {
        try {
            $o = Get-Content $script:sessionFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $serial = [string]$o.serial
            $mode = [int]$o.mode
            $value = [int]$o.value
            $applied = [double]$o.applied
        } catch { }
    }
    if (-not $serial -and $null -eq $applied) { return $false }   # 没有记录：什么都不碰，别去动用户亮度设置

    $serial = Get-AnySerial -Prefer $serial
    if (-not $serial) { return $false }                           # 手机不在线：记录留着，下次连上再还原

    $wanted = if ($null -ne $applied) { [double]$applied } else { 0.35 }
    if ($wanted -lt 0.06) { $wanted = 0.06 }

    [void](Enable-Screen -Device $serial)                          # 关键：屏灭时写入会被丢掉
    # 先切手动，不然自动亮度会立刻把写入覆盖（这台机上会覆盖成 0.0）
    Set-BrightnessMode -Device $serial -Mode 0
    Start-Sleep -Milliseconds 250
    if ($null -ne $value) { Set-BrightnessSetting -Device $serial -Value $value }

    $ok = $false
    for ($i = 0; $i -lt 3; $i++) {
        [void](Set-DisplayBrightness -Device $serial -Ratio $wanted)
        Start-Sleep -Milliseconds 1100
        $a = Get-AppliedBrightness -Device $serial
        if ($null -ne $a -and $a -gt 0.05) { $ok = $true; break }
    }
    if (-not $ok) {
        & $script:adb -s $serial shell 'cmd display reset-brightness-configuration' 2>&1 | Out-Null
        Start-Sleep -Milliseconds 600
        [void](Set-DisplayBrightness -Device $serial -Ratio $wanted)
        Start-Sleep -Milliseconds 1100
        $a = Get-AppliedBrightness -Device $serial
        $ok = ($null -ne $a -and $a -gt 0.05)
    }
    if (-not $ok) { return $false }

    # 原先开着自动亮度就写回自动；但若自动亮度在暗环境立刻把屏算成全黑，
    # 就退回手动 + 原值，保证用户拿起手机能看清（状态里会说明）
    if ($mode -eq 1) {
        Set-BrightnessMode -Device $serial -Mode 1
        Start-Sleep -Milliseconds 1400
        $a = Get-AppliedBrightness -Device $serial
        if ($null -ne $a -and $a -le 0.05) {
            Set-BrightnessMode -Device $serial -Mode 0
            Start-Sleep -Milliseconds 250
            if ($null -ne $value) { Set-BrightnessSetting -Device $serial -Value $value }
            [void](Set-DisplayBrightness -Device $serial -Ratio $wanted)
            Start-Sleep -Milliseconds 600
        }
    }

    Remove-Item $script:sessionFile -Force -ErrorAction SilentlyContinue
    return $true
}

# 兜底：没有记录但实际输出亮度被压到极低时，恢复到能看清。
# 只在屏幕本来就亮着时动手 —— 屏灭着去「修」等于替用户点亮手机，属于越界。
function Repair-BrightnessIfStuck {
    param([string]$Device)
    if (-not $Device) { $Device = Get-AnySerial }
    if (-not $Device) { return }
    if ((Get-ScreenState -Device $Device) -ne 'ON') { return }
    $applied = Get-AppliedBrightness -Device $Device
    if ($null -ne $applied -and $applied -gt 0.05) { return }
    Set-BrightnessMode -Device $Device -Mode 0
    Start-Sleep -Milliseconds 200
    [void](Set-DisplayBrightness -Device $Device -Ratio 0.25)
    Set-BrightnessSetting -Device $Device -Value 128
    Start-Sleep -Milliseconds 800
}

# ---------- standalone CLI ----------
if ($Status) {
    $d = Get-AnySerial -Prefer $Serial
    Write-Host ('device  = ' + $d)
    if ($d) { Write-Host ('screen  = ' + (Get-ScreenState -Device $d)) }
    $cur = Get-BrightnessValue -Device $d
    if ($cur) {
        Write-Host ('mode    = ' + $cur.mode + '   settings value = ' + $cur.value)
        Write-Host ('applied = ' + $cur.applied + '   (0 = 面板最低档，1 = 满亮)')
    } else { Write-Host '读不到亮度' }
    Write-Host ('session = ' + $script:sessionFile + '  exists=' + (Test-Path $script:sessionFile))
}
if ($Apply) {
    $d = Get-AnySerial -Prefer $Serial
    $saved = Save-BrightnessSession -Device $d
    Write-Host ('saved = ' + $saved)
    if ($saved) { Write-Host ('applied ok = ' + (Apply-DimBrightness -Device $d)) }
}
if ($Restore) {
    Write-Host ('restored = ' + (Restore-Brightness))
}
