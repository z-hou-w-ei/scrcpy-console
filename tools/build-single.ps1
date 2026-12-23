# 把整个控制台打成一个单文件 exe（热点改名也在里面）。
#   powershell -ExecutionPolicy Bypass -File tools\build-single.ps1
#   powershell ... -Source "D:\somewhere\scrcpy" -Out "C:\HACKAPP\手机投屏.exe"
#
# -Source 是一个可用的运行目录（scrcpy-core.exe、adb、依赖 dll、src/*.ps1、图标、tools/*.cmd）。
# 产物默认落在 dist\（.gitignore 已忽略），不要提交 exe 本身。

param(
    [string]$Source = 'C:\HACKAPP\scrcpy',
    [string]$Out = ''
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $Out) {
    New-Item -ItemType Directory -Path (Join-Path $repo 'dist') -Force | Out-Null
    $Out = Join-Path $repo 'dist\手机投屏.exe'
}

$files = @(
    'adb.exe', 'AdbWinApi.dll', 'AdbWinUsbApi.dll',
    'avcodec-63.dll', 'avformat-63.dll', 'avutil-61.dll', 'swresample-7.dll',
    'SDL3.dll', 'libusb-1.0.dll',
    'scrcpy-core.exe', 'scrcpy-server',
    'scrcpy.ico', 'scrcpy.png', 'disconnected.png', 'LICENSE.txt',
    'scrcpy-gui.ps1', 'wifi-pair.ps1', 'brightness.ps1', 'hotspot.ps1',
    'ime-watch.ps1', 'phone-screen.ps1', 'send-keys.ps1',
    '开启热点.cmd', '关闭热点.cmd', '热点开关.cmd'
)

foreach ($f in $files) {
    if (-not (Test-Path -LiteralPath (Join-Path $Source $f))) { throw "缺少源文件: $Source\$f" }
}

# 构建号：脚本哈希 + 总长度；内容一变，新版就解包到新目录（不会和正在运行的 adb 抢文件锁）
$total = 0
foreach ($f in $files) { $total += (Get-Item -LiteralPath (Join-Path $Source $f)).Length }
$guiHash = (Get-FileHash -LiteralPath (Join-Path $Source 'scrcpy-gui.ps1') -Algorithm SHA256).Hash.Substring(0, 8)
$buildId = "v$total-$guiHash"

$buildDir = Join-Path $repo 'build'
if (Test-Path $buildDir) { Remove-Item $buildDir -Recurse -Force }
New-Item -ItemType Directory -Path $buildDir | Out-Null
$buildIdFile = Join-Path $buildDir '__build.txt'
[System.IO.File]::WriteAllText($buildIdFile, $buildId, (New-Object System.Text.UTF8Encoding($false)))

$csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) { throw 'csc.exe 不存在' }

$hostCs = Join-Path $repo 'src\launcher\SingleFileHost.cs'
$argsList = New-Object System.Collections.Generic.List[string]
$argsList.AddRange([string[]]@(
        '/nologo', '/target:winexe', '/platform:anycpu', '/optimize+',
        "/out:$Out",
        "/win32icon:$(Join-Path $Source 'scrcpy.ico')",
        '/reference:System.dll', '/reference:System.Windows.Forms.dll',
        '/reference:System.Drawing.dll',
        $hostCs
    ))
$argsList.Add("/resource:$buildIdFile,r.__build")
foreach ($f in $files) { $argsList.Add("/resource:$(Join-Path $Source $f),r.$f") }

if (Test-Path -LiteralPath $Out) { Remove-Item -LiteralPath $Out -Force }
& $csc $argsList.ToArray()
if ($LASTEXITCODE -ne 0) { throw "csc 失败: $LASTEXITCODE" }

$fi = Get-Item -LiteralPath $Out
'构建号 ' + $buildId
'输出   ' + $fi.FullName
'大小   ' + ('{0:N1} MB' -f ($fi.Length / 1MB))
