# Phone screen launcher: starts scrcpy over USB and forces the scrcpy window
# to use the US English keyboard layout, so raw letters reach the phone
# (otherwise the Windows Chinese IME swallows letter keys and only its
# composition window pops up at the top-left of the desktop).

$ErrorActionPreference = 'SilentlyContinue'
$here   = Split-Path -Parent $MyInvocation.MyCommand.Path
$scrcpy = Join-Path $here 'scrcpy-core.exe'
$adb    = Join-Path $here 'adb.exe'
$title  = 'MEIZU'

if (-not (Test-Path $scrcpy)) { Write-Host "scrcpy.exe not found: $scrcpy"; exit 1 }

# Pick a USB serial; fall back to the first usb/emulator device seen by adb
$serial = ''
$lines = & $adb devices 2>$null
foreach ($l in $lines) {
    if ($l -match '^\s*([^\s]+)\s+device') {
        $serial = $Matches[1]
        if ($serial -match ':') { continue }   # skip tcpip entries
        break
    }
}

$argList = @()
if ($serial) { $argList += @('-s', $serial) }
# Mouse: "sdk" uses absolute positioning and never captures the pointer, so the
# cursor can leave the window freely. ("uhid" gives relative/game-style control
# but locks the pointer inside the window until Alt is pressed.)
$argList += @('--keyboard=uhid', '--mouse=sdk', '--max-fps=60', '--video-bit-rate=16M', "--window-title=$title")

Start-Process -FilePath $scrcpy -ArgumentList $argList

# Force US keyboard layout on the scrcpy window
$sig = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class PhoneWin {
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc f, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr LoadKeyboardLayout(string id, uint flags);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
  public static IntPtr Find(string title) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      StringBuilder t = new StringBuilder(256);
      GetWindowText(h, t, 256);
      if (t.ToString() == title) { found = h; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  public static void ToEnglish(IntPtr h) {
    IntPtr hkl = LoadKeyboardLayout("00000409", 1);
    PostMessage(h, 0x0050, IntPtr.Zero, hkl);
  }
}
'@
Add-Type -TypeDefinition $sig -ErrorAction SilentlyContinue

$switched = $false
for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 500
    $h = [PhoneWin]::Find($title)
    if ($h -ne [IntPtr]::Zero) {
        Start-Sleep -Milliseconds 800
        [PhoneWin]::ToEnglish($h)
        $switched = $true
        break
    }
}

# Background focus watcher: English layout while the scrcpy window is focused,
# original layout everywhere else.
$watch = Join-Path $here 'ime-watch.ps1'
if ($switched -and (Test-Path $watch)) {
    Start-Process -FilePath 'powershell.exe' `
        -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', "`"$watch`"") `
        -WindowStyle Hidden
}
