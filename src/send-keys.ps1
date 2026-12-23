param([string]$title = 'MEIZU', [string]$keys = '')

$sig = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class PhoneKeys {
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool attach);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc f, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr SetFocus(IntPtr h);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr h, bool altTab);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, IntPtr extra);
  [DllImport("user32.dll")] public static extern IntPtr LoadKeyboardLayout(string id, uint flags);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
  public static string Cur(){ IntPtr h=GetForegroundWindow(); StringBuilder t=new StringBuilder(256); GetWindowText(h,t,256); return t.ToString(); }
  public static IntPtr Find(string title){
    IntPtr f=IntPtr.Zero;
    EnumWindows((h,l)=>{ StringBuilder t=new StringBuilder(256); GetWindowText(h,t,256); if(t.ToString()==title){f=h;return false;} return true;}, IntPtr.Zero);
    return f;
  }
  public static bool Grab(IntPtr h){
    for(int i=0;i<6;i++){
      SwitchToThisWindow(h,true); System.Threading.Thread.Sleep(150);
      if(GetForegroundWindow()==h) return true;
      keybd_event(0x12,0,0,IntPtr.Zero); keybd_event(0x12,0,2,IntPtr.Zero); System.Threading.Thread.Sleep(80);
      ShowWindow(h,9); BringWindowToTop(h);
      IntPtr fg=GetForegroundWindow(); uint p1,p2; uint t1=GetWindowThreadProcessId(fg,out p1); uint t2=GetWindowThreadProcessId(h,out p2);
      if(t1!=t2) AttachThreadInput(t1,t2,true);
      SetForegroundWindow(h); SetFocus(h);
      if(t1!=t2) AttachThreadInput(t1,t2,false);
      System.Threading.Thread.Sleep(200);
      if(GetForegroundWindow()==h) return true;
    }
    return false;
  }
  public static void ToEnglish(IntPtr h){ IntPtr hkl = LoadKeyboardLayout("00000409", 1); PostMessage(h, 0x0050, IntPtr.Zero, hkl); }
}
'@
Add-Type -TypeDefinition $sig -ErrorAction SilentlyContinue

$h = [PhoneKeys]::Find($title)
if ($h -eq [IntPtr]::Zero) { Write-Output 'WINDOW_NOT_FOUND'; exit 1 }
[PhoneKeys]::Grab($h) | Out-Null
[PhoneKeys]::ToEnglish($h)
Start-Sleep -Milliseconds 700
if ($keys -ne '') {
  $ws = New-Object -ComObject WScript.Shell
  $ws.SendKeys($keys)
}
Write-Output ('FOREGROUND=' + [PhoneKeys]::Cur())
