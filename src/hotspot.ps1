<#
  hotspot.ps1 - Windows 移动热点开关 / 改名 / 会话还原（无需管理员权限）

  用法：
    powershell -NoProfile -ExecutionPolicy Bypass -File hotspot.ps1 -Action status
    powershell -NoProfile -ExecutionPolicy Bypass -File hotspot.ps1 -Action start
    powershell -NoProfile -ExecutionPolicy Bypass -File hotspot.ps1 -Action stop
    powershell -NoProfile -ExecutionPolicy Bypass -File hotspot.ps1 -Action toggle
    powershell -NoProfile -ExecutionPolicy Bypass -File hotspot.ps1 -Action info [-Quiet]
    powershell -NoProfile -ExecutionPolicy Bypass -File hotspot.ps1 -Action prepare [-Ssid scrcpy] [-Passphrase 12345678]
    powershell -NoProfile -ExecutionPolicy Bypass -File hotspot.ps1 -Action restore

  说明：
    * 走 Windows 自带的 WinRT 网络共享接口，等同于设置里"移动热点"的开关。
    * prepare：先记住原来的开关状态、名称、密码（写到 hotspot-session.json），
      再把热点改成 -Ssid / -Passphrase 指定的名称密码，并确保热点处于开启状态。
    * restore：按 hotspot-session.json 把名称密码改回去，并恢复原来的开关状态
      （原来开着就还开着，原来关着就关掉），完成后删除会话文件。
    * info -Quiet：机读输出三行 state= / ssid= / pass= ，供控制台调用。
    * 本脚本必须在 Windows PowerShell 5.1 下运行（WinRT 投影依赖它），
      若用 PowerShell 7 调用会自动降级转交给 5.1。
#>

param(
    [ValidateSet('start', 'stop', 'status', 'toggle', 'info', 'prepare', 'restore')]
    [string]$Action = 'status',
    [string]$Ssid,
    [string]$Passphrase,
    [switch]$Quiet
)

# ---- 保证在 Windows PowerShell 5.1 中运行（WinRT 需要） ----
if ($PSVersionTable.PSEdition -eq 'Core') {
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path $ps51) {
        $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Action', $Action)
        if ($Ssid) { $argv += @('-Ssid', $Ssid) }
        if ($Passphrase) { $argv += @('-Passphrase', $Passphrase) }
        if ($Quiet) { $argv += '-Quiet' }
        & $ps51 @argv
        exit $LASTEXITCODE
    }
}

$ErrorActionPreference = 'Stop'
$scriptName = '热点'
$sessionDir = $env:SCRCPY_DATA_DIR
if (-not $sessionDir) { $sessionDir = $PSScriptRoot }
$sessionFile = Join-Path $sessionDir 'hotspot-session.json'

function Write-Line([string]$text, [string]$color = 'Gray') {
    if (-not $Quiet) { Write-Host $text -ForegroundColor $color }
}

function Get-TetheringManager {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
    $null = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime]
    $null = [Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
    $null = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime]

    $profile = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
    if (-not $profile) { throw '当前没有可用的网络连接，热点无法共享上网。' }
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($profile)
}

function Await-Operation($operation, $resultType) {
    $asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.IsGenericMethod
        })[0]
    $task = $asTask.MakeGenericMethod($resultType).Invoke($null, @($operation))
    $task.Wait(-1) | Out-Null
    $task.Result
}

function Await-Action($operation) {
    # ConfigureAccessPointAsync 返回 IAsyncAction（无结果），要挑非泛型的 AsTask
    $mi = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
            $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
        })[0]
    $task = $mi.Invoke($null, @($operation))
    $task.Wait(-1) | Out-Null
}

function Get-State([string]$enumValue) {
    switch ($enumValue) {
        'On' { '已开启' }
        'Off' { '已关闭' }
        'Starting' { '正在开启' }
        'Stopping' { '正在关闭' }
        default { $enumValue }
    }
}

function Wait-State($manager, [string]$want, [int]$tries = 20, [int]$delayMs = 500) {
    for ($i = 0; $i -lt $tries; $i++) {
        if ([string]$manager.TetheringOperationalState -eq $want) { return $true }
        Start-Sleep -Milliseconds $delayMs
    }
    return ([string]$manager.TetheringOperationalState -eq $want)
}

function Start-Tethering($manager) {
    if ([string]$manager.TetheringOperationalState -eq 'On') { return $true }
    $result = Await-Operation ($manager.StartTetheringAsync()) ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
    if ([string]$result.Status -ne 'Success') {
        Write-Line ("[$scriptName] 开启失败：" + $result.Status + ' ' + $result.AdditionalErrorMessage) 'Red'
        return $false
    }
    return $true
}

function Stop-Tethering($manager) {
    if ([string]$manager.TetheringOperationalState -eq 'Off') { return $true }
    $result = Await-Operation ($manager.StopTetheringAsync()) ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
    if ([string]$result.Status -ne 'Success') {
        Write-Line ("[$scriptName] 关闭失败：" + $result.Status + ' ' + $result.AdditionalErrorMessage) 'Red'
        return $false
    }
    return $true
}

function Set-AccessPoint($manager, [string]$newSsid, [string]$newPass) {
    $cfg = New-Object Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration
    $cfg.Ssid = $newSsid
    if ($newPass) { $cfg.Passphrase = $newPass }
    Await-Action ($manager.ConfigureAccessPointAsync($cfg))
    # 回读校验：Windows 偶尔会拒绝非法字符但 Async 不抛异常
    $now = $manager.GetCurrentAccessPointConfiguration()
    if ([string]$now.Ssid -ne $newSsid) { throw ('名称写入未生效，当前为 ' + $now.Ssid) }
    if ($newPass -and [string]$now.Passphrase -ne $newPass) { throw '密码写入未生效' }
    return $now
}

function Save-Session([string]$state, [string]$ssid, [string]$pass, [string]$wantSsid, [string]$wantPass) {
    $obj = [ordered]@{
        Time       = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        WasOn      = ($state -eq 'On')
        Ssid       = $ssid
        Passphrase = $pass
        WantSsid   = $wantSsid
        WantPass   = $wantPass
    }
    [System.IO.File]::WriteAllText($sessionFile, ($obj | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
}

function Read-Session {
    if (-not (Test-Path $sessionFile)) { return $null }
    try { return (Get-Content $sessionFile -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { return $null }
}

try {
    $manager = Get-TetheringManager
}
catch {
    Write-Line ("[$scriptName] 初始化失败：" + $_.Exception.Message) 'Red'
    exit 1
}

$stateNow = [string]$manager.TetheringOperationalState

switch ($Action) {
    'status' {
        if ($Quiet) {
            # 机读模式：只输出原始状态值（On / Off / Starting / Stopping），供控制台调用
            Write-Output $stateNow
            exit 0
        }
        Write-Line ("[$scriptName] 当前状态：" + (Get-State $stateNow)) 'Cyan'
        Write-Line ("[$scriptName] 已连接设备：" + $manager.TetheringClients.Count) 'Gray'
        $c = $manager.GetCurrentAccessPointConfiguration()
        Write-Line ("[$scriptName] 名称：" + $c.Ssid + '   密码：' + $c.Passphrase) 'Gray'
        exit 0
    }
    'info' {
        $c = $manager.GetCurrentAccessPointConfiguration()
        if ($Quiet) {
            Write-Output ('state=' + $stateNow)
            Write-Output ('ssid=' + $c.Ssid)
            Write-Output ('pass=' + $c.Passphrase)
            exit 0
        }
        Write-Line ("[$scriptName] 状态：" + (Get-State $stateNow) + '  名称：' + $c.Ssid + '  密码：' + $c.Passphrase) 'Cyan'
        exit 0
    }
    'start' {
        if ($stateNow -eq 'On') {
            Write-Line ("[$scriptName] 已经是开启状态，无需重复操作。") 'Yellow'
            exit 0
        }
        if (-not (Start-Tethering $manager)) { exit 2 }
        Write-Line ("[$scriptName] 热点已开启（已连接设备：" + $manager.TetheringClients.Count + "）") 'Green'
        exit 0
    }
    'stop' {
        if ($stateNow -eq 'Off') {
            Write-Line ("[$scriptName] 已经是关闭状态，无需重复操作。") 'Yellow'
            exit 0
        }
        if (-not (Stop-Tethering $manager)) { exit 2 }
        Write-Line ("[$scriptName] 热点已关闭。") 'Green'
        exit 0
    }
    'toggle' {
        if ($stateNow -eq 'On') {
            if (-not (Stop-Tethering $manager)) { exit 2 }
            $okText = '已关闭'
        }
        else {
            if (-not (Start-Tethering $manager)) { exit 2 }
            $okText = '已开启'
        }
        Write-Line ("[$scriptName] 热点$okText。") 'Green'
        exit 0
    }
    'prepare' {
        $wantSsid = if ($Ssid) { $Ssid } else { 'scrcpy' }
        $wantPass = if ($Passphrase) { $Passphrase } else { '12345678' }

        $cfgNow = $manager.GetCurrentAccessPointConfiguration()
        $origSsid = [string]$cfgNow.Ssid
        $origPass = [string]$cfgNow.Passphrase

        # 会话只在第一次 prepare 时写：已有会话说明上次没还原干净，
        # 不能用现在的（可能已经是 scrcpy）覆盖真正的原始值。
        if (-not (Test-Path $sessionFile)) {
            Save-Session $stateNow $origSsid $origPass $wantSsid $wantPass
            Write-Line ("[$scriptName] 已记住原状态：" + (Get-State $stateNow) + '，原名称：' + $origSsid) 'Gray'
        }

        $needRename = ($origSsid -ne $wantSsid) -or ($origPass -ne $wantPass)
        if ($needRename) {
            # 开着的时候改名称会让已连上的手机掉线，先关再改更稳
            if ([string]$manager.TetheringOperationalState -ne 'Off') {
                [void](Stop-Tethering $manager)
                [void](Wait-State $manager 'Off')
            }
            try {
                [void](Set-AccessPoint $manager $wantSsid $wantPass)
                Write-Line ("[$scriptName] 已改名为 " + $wantSsid + '，密码 ' + $wantPass) 'Green'
            }
            catch {
                Write-Line ("[$scriptName] 改名失败：" + $_.Exception.Message) 'Red'
                Write-Line ("[$scriptName] 继续沿用原来的名称 " + $origSsid) 'Yellow'
            }
        }

        if (-not (Start-Tethering $manager)) { exit 2 }
        [void](Wait-State $manager 'On')
        $c = $manager.GetCurrentAccessPointConfiguration()
        Write-Line ("[$scriptName] 热点就绪：" + $c.Ssid + ' / ' + $c.Passphrase + '（已连接设备：' + $manager.TetheringClients.Count + '）') 'Green'
        exit 0
    }
    'restore' {
        $s = Read-Session
        if (-not $s) {
            Write-Line ("[$scriptName] 没有待还原的热点会话。") 'Yellow'
            exit 0
        }
        # 先关：名称/密码在开着的时候改，会连带把已连设备踢下线
        if ([string]$manager.TetheringOperationalState -ne 'Off') {
            [void](Stop-Tethering $manager)
            [void](Wait-State $manager 'Off')
        }
        $now = $manager.GetCurrentAccessPointConfiguration()
        if ([string]$now.Ssid -ne [string]$s.Ssid -or ([string]$s.Passphrase -and [string]$now.Passphrase -ne [string]$s.Passphrase)) {
            try {
                [void](Set-AccessPoint $manager ([string]$s.Ssid) ([string]$s.Passphrase))
                Write-Line ("[$scriptName] 名称密码已还原：" + $s.Ssid) 'Green'
            }
            catch {
                Write-Line ("[$scriptName] 还原名称密码失败：" + $_.Exception.Message) 'Red'
            }
        }
        if ($s.WasOn) {
            if (Start-Tethering $manager) {
                [void](Wait-State $manager 'On')
                Write-Line ("[$scriptName] 原先是开着的，已重新开启。") 'Green'
            }
        }
        else {
            Write-Line ("[$scriptName] 原先就是关着的，保持关闭。") 'Green'
        }
        Remove-Item $sessionFile -Force -ErrorAction SilentlyContinue
        exit 0
    }
}
