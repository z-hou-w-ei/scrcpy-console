using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading;

// 手机投屏 -- single-file build of the scrcpy console.
//
// Everything the console needs (scrcpy-core.exe, adb, the SDL/FFmpeg DLLs, the
// scripts, the icons, the .cmd helpers) is carried inside this one exe as embedded
// resources. On start it unpacks them to
//     %LOCALAPPDATA%\ScrcpyConsole\app
// and runs scrcpy-gui.ps1 with the in-box Windows PowerShell 5.1, hidden, no console.
//
// User state (wifi.json, brightness-session.json, hotspot-session.json, *.log) is
// deliberately NOT embedded: it lives in that same folder and is never overwritten,
// so remembered devices and the hotspot restore record survive version updates.
internal static class Program
{
    private const string Prefix = "r.";
    private const string BuildResource = "r.__build";

    private static readonly string[] Files =
    {
        "adb.exe",
        "AdbWinApi.dll",
        "AdbWinUsbApi.dll",
        "avcodec-63.dll",
        "avformat-63.dll",
        "avutil-61.dll",
        "swresample-7.dll",
        "SDL3.dll",
        "libusb-1.0.dll",
        "scrcpy-core.exe",
        "scrcpy-server",
        "scrcpy.ico",
        "scrcpy.png",
        "disconnected.png",
        "LICENSE.txt",
        "scrcpy-gui.ps1",
        "wifi-pair.ps1",
        "brightness.ps1",
        "hotspot.ps1",
        "ime-watch.ps1",
        "phone-screen.ps1",
        "send-keys.ps1",
        "开启热点.cmd",
        "关闭热点.cmd",
        "热点开关.cmd",
    };

    [STAThread]
    private static int Main(string[] args)
    {
        string root = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "ScrcpyConsole");

        bool unpackOnly = false;
        var passthrough = new StringBuilder();
        foreach (string a in args)
        {
            string v = a.Trim('-', '/').ToLowerInvariant();
            if (v == "unpack" || v == "diag" || v == "verify") { unpackOnly = true; continue; }
            // --auto / --wifi 之类交给 scrcpy-gui.ps1 自己解析
            passthrough.Append(' ').Append(Quote(a));
        }

        string buildId;
        string appDir;
        string dataDir = Path.Combine(root, "data");
        try
        {
            buildId = SafeId(ReadText(Assembly.GetExecutingAssembly(), BuildResource));
            appDir = Path.Combine(root, "app", buildId);
        }
        catch (Exception ex)
        {
            LogCrash("read-build", ex);
            ShowError("程序损坏（读不到内置资源）：\r\n" + ex.Message);
            return 1;
        }

        try
        {
            Directory.CreateDirectory(dataDir);
            MigrateLegacyState(Path.Combine(root, "app"), dataDir);
            Unpack(appDir);
            CleanOldVersions(Path.Combine(root, "app"), buildId);
        }
        catch (Exception ex)
        {
            LogCrash("unpack", ex);
            ShowError("解包失败：\r\n" + ex.Message + "\r\n\r\n目标目录：" + appDir);
            return 1;
        }

        if (unpackOnly)
        {
            Console.Out.WriteLine("unpacked to " + appDir);
            return 0;
        }

        string script = Path.Combine(appDir, "scrcpy-gui.ps1");
        if (!File.Exists(script))
        {
            ShowError("缺少 scrcpy-gui.ps1：" + script);
            return 1;
        }

        string ps = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.System),
            @"WindowsPowerShell\v1.0\powershell.exe");
        if (!File.Exists(ps)) ps = "powershell.exe";

        try
        {
            var psi = new ProcessStartInfo();
            psi.FileName = ps;
            psi.Arguments = "-NoProfile -NoLogo -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"" + passthrough.ToString();
            psi.WorkingDirectory = appDir;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            // 脚本把 wifi.json / 会话 / 日志放进这个目录，升级换版本也不会丢
            try { psi.EnvironmentVariables["SCRCPY_DATA_DIR"] = dataDir; } catch { }
            Process.Start(psi);
            return 0;
        }
        catch (Exception ex)
        {
            ShowError("启动失败：\r\n" + ex.Message);
            return 1;
        }
    }

    private static void Unpack(string appDir)
    {
        Directory.CreateDirectory(appDir);

        Assembly asm = Assembly.GetExecutingAssembly();
        bool incomplete = false;

        foreach (string name in Files)
        {
            string target = Path.Combine(appDir, name);
            if (File.Exists(target)) continue;
            byte[] data = ReadBytes(asm, Prefix + name);
            if (data == null) { incomplete = true; continue; }
            File.WriteAllBytes(target, data);
        }

        if (incomplete)
        {
            // 个别文件缺资源（例如中文名在非 UTF-8 源码里丢了），记一笔，界面仍可跑
            LogCrash("unpack-partial", new Exception("some embedded files were not found"));
        }
    }

    // 老版本把 wifi.json / *-session.json 放在 app 根目录，升级时搬到 data
    private static void MigrateLegacyState(string legacyRoot, string dataDir)
    {
        try
        {
            if (!Directory.Exists(legacyRoot)) return;
            string[] names = { "wifi.json", "wifi.json.bak", "hotspot-session.json", "brightness-session.json" };
            foreach (string n in names)
            {
                string src = Path.Combine(legacyRoot, n);
                string dst = Path.Combine(dataDir, n);
                if (File.Exists(src) && !File.Exists(dst))
                {
                    try { File.Copy(src, dst, false); } catch { }
                }
            }
        }
        catch { }
    }

    // 只留下当前版本的目录，旧版本清掉（正被占用的就算了）
    private static void CleanOldVersions(string appRoot, string keep)
    {
        try
        {
            if (!Directory.Exists(appRoot)) return;
            foreach (string dir in Directory.GetDirectories(appRoot))
            {
                string name = Path.GetFileName(dir);
                if (string.Equals(name, keep, StringComparison.OrdinalIgnoreCase)) continue;
                if (!name.StartsWith("v", StringComparison.OrdinalIgnoreCase)) continue;  // 不动非版本目录
                try { Directory.Delete(dir, true); } catch { }
            }

            // 早期版本把静态文件直接铺在 app 根目录，现在都在版本子目录里，清掉免得误导
            foreach (string f in Directory.GetFiles(appRoot))
            {
                string n = Path.GetFileName(f);
                if (n == ".build") continue;
                if (Array.IndexOf(Files, n) < 0) continue;
                try { File.Delete(f); } catch { }
            }
        }
        catch { }
    }

    private static string SafeId(string raw)
    {
        var sb = new StringBuilder();
        foreach (char c in (raw ?? "").Trim())
        {
            sb.Append(char.IsLetterOrDigit(c) || c == '-' || c == '.' || c == '_' ? c : '_');
        }
        string id = sb.ToString();
        return id.Length == 0 ? "v0" : id;
    }

    private static byte[] ReadBytes(Assembly asm, string name)
    {
        using (Stream s = asm.GetManifestResourceStream(name))
        {
            if (s == null) return null;
            var ms = new MemoryStream();
            s.CopyTo(ms);
            return ms.ToArray();
        }
    }

    private static string ReadText(Assembly asm, string name)
    {
        byte[] data = ReadBytes(asm, name);
        if (data == null) return "";
        return new UTF8Encoding(false).GetString(data);
    }

    private static string Quote(string s)
    {
        if (s == null || s.Length == 0) return "\"\"";
        if (s.IndexOf(' ') < 0 && s.IndexOf('\t') < 0 && s.IndexOf('"') < 0) return s;
        return "\"" + s.Replace("\"", "\\\"") + "\"";
    }

    private static void LogCrash(string where, Exception ex)
    {
        try
        {
            string p = Path.Combine(Path.GetTempPath(), "手机投屏-error.log");
            File.AppendAllText(p, DateTime.Now.ToString("s") + " [" + where + "] " + ex + "\r\n",
                new UTF8Encoding(true));
        }
        catch { }
    }

    private static void ShowError(string message)
    {
        try
        {
            System.Windows.Forms.MessageBox.Show(message, "手机投屏", System.Windows.Forms.MessageBoxButtons.OK,
                System.Windows.Forms.MessageBoxIcon.Error);
        }
        catch
        {
            try { Console.Error.WriteLine(message); } catch { }
        }
    }
}
