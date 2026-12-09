#Requires -Version 5.1
<#
  wifi-pair.ps1 - Android 11+「无线调试」配对 / 连接助手

  被 scrcpy-gui.ps1 以 dot-source 方式加载（提供 Get-MdnsServices / Connect-AdbTarget /
  Invoke-AdbPair / Get-SavedTarget / Save-Target 等函数），也可以单独跑命令排查：

     powershell -File wifi-pair.ps1 -Mdns
     powershell -File wifi-pair.ps1 -Pair 192.168.137.198:39683 -Code 913288
     powershell -File wifi-pair.ps1 -Connect 192.168.137.198:42737

  说明：
    * 无线调试（adb pair）不需要 USB，也不需要 adb tcpip 5555。
    * 配对端口只在手机「使用配对码配对设备」弹窗打开期间有效，关闭即失效。
    * 连接端口是无线调试页面顶部「IP 地址和端口」那个，重启手机会变。
    * 本机地址/配置写在脚本同目录 wifi.json，不进仓库。
#>

param(
    [switch]$Mdns,
    [string]$Pair,
    [string]$Code,
    [string]$Connect,
    [string]$AdbExe,
    [switch]$VerboseOutput,
    [switch]$History,
    [string]$HistoryRemove,
    [string]$FindPort
)

$script:adb = if ($AdbExe) { $AdbExe } else { Join-Path $PSScriptRoot 'adb.exe' }

# ---------- basic adb wrappers ----------

function Get-ConnectedDevices {
    $list = @()
    if (-not (Test-Path $script:adb)) { return $list }
    foreach ($line in (& $script:adb devices 2>$null)) {
        if ($line -match '^\s*([^\s]+)\s+device\b') { $list += $Matches[1] }
    }
    return $list
}

function Get-MdnsServices {
    # 解析 `adb mdns services`，返回 Name / Type / Address(ip:port) / IP / Port
    $items = @()
    if (-not (Test-Path $script:adb)) { return $items }
    $raw = (& $script:adb mdns services 2>&1) -join "`n"
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^\s*(\S+)\s+(\S+)\s+(\d{1,3}(?:\.\d{1,3}){3}):(\d{1,5})\s*$') {
            $items += [pscustomobject]@{
                Name    = $Matches[1]
                Type    = $Matches[2]
                Address = ($Matches[3] + ':' + $Matches[4])
                IP      = $Matches[3]
                Port    = [int]$Matches[4]
            }
        }
    }
    return $items
}

function Get-LocalPrefixes {
    # 本机所有在线网卡的 /24 前缀，用来判断 mDNS 广播是不是"我们这一侧"的设备
    $prefixes = @()
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            foreach ($u in $nic.GetIPProperties().UnicastAddresses) {
                if ($u.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $b = $u.Address.GetAddressBytes()
                if ($b[0] -eq 127) { continue }
                $prefixes += ("{0}.{1}.{2}." -f $b[0], $b[1], $b[2])
            }
        }
    } catch { }
    return $prefixes
}

function Test-LocalIp {
    param([string]$IP, [string[]]$Prefixes)
    if (-not $IP -or -not $Prefixes) { return $false }
    foreach ($p in $Prefixes) {
        if ($IP.StartsWith($p)) { return $true }
    }
    return $false
}

function Get-PairingTarget {
    # 手机开着「使用配对码配对设备」弹窗时才会广播 _adb-tls-pairing._tcp
    $all = Get-MdnsServices
    $prefixes = Get-LocalPrefixes
    $any = ''
    foreach ($s in $all) {
        if ($s.Type -notlike '*pairing*') { continue }
        if (Test-LocalIp -IP $s.IP -Prefixes $prefixes) { return $s.Address }
        if (-not $any) { $any = $s.Address }
    }
    return $any
}

function Get-ConnectionTarget {
    # 优先无线调试的连接端口（_adb-tls-connect），其次旧的 adb tcpip 5555 通告；
    # 两者都优先选本机网段内的设备，避免连到同一局域网里别人的手机。
    $all = Get-MdnsServices
    $prefixes = Get-LocalPrefixes
    $tls = @()
    $classic = @()
    foreach ($s in $all) {
        if ($s.Type -like '*connect*') { $tls += $s }
        elseif ($s.Type -eq '_adb._tcp') { $classic += $s }
    }
    foreach ($s in $tls) { if (Test-LocalIp -IP $s.IP -Prefixes $prefixes) { return $s.Address } }
    if ($tls.Count -gt 0) { return $tls[0].Address }
    foreach ($s in $classic) { if (Test-LocalIp -IP $s.IP -Prefixes $prefixes) { return $s.Address } }
    return ''
}

function Connect-AdbTarget {
    param([string]$Target, [int]$WaitMs = 6000)
    if (-not $Target) { return '' }
    $Target = $Target.Trim()
    if ($Target -notmatch ':') { $Target = $Target + ':5555' }
    if ($VerboseOutput) { Write-Host "adb connect $Target" }
    (& $script:adb connect $Target 2>&1) | Out-Null
    $deadline = (Get-Date).AddMilliseconds($WaitMs)
    while ((Get-Date) -lt $deadline) {
        foreach ($d in (Get-ConnectedDevices)) { if ($d -eq $Target) { return $d } }
        Start-Sleep -Milliseconds 600
    }
    return ''
}

function Invoke-AdbPair {
    param([string]$Target, [string]$Code)
    if (-not $Target -or -not $Code) { return @{ ok = $false; msg = '配对地址或配对码为空' } }
    $Code = ($Code -replace '\s', '')
    if ($Code -notmatch '^\d{6}$') { return @{ ok = $false; msg = '配对码应为 6 位数字' } }
    if ($Target -notmatch ':') { return @{ ok = $false; msg = '配对地址应包含端口，例如 192.168.137.198:39683' } }
    $raw = (& $script:adb pair $Target $Code 2>&1) -join "`n"
    $raw = $raw.Trim()
    if ($VerboseOutput) { Write-Host $raw }
    if ($raw -match 'Successfully paired') { return @{ ok = $true; msg = $raw } }
    return @{ ok = $false; msg = $raw }
}

function Disconnect-AdbTarget {
    param([string]$Target)
    if (-not $Target) { return }
    (& $script:adb disconnect $Target 2>&1) | Out-Null
}

# ---------- 端口嗅探：无线调试的连接端口每次开启都会变 ----------
# 做法：历史端口快试 -> mDNS 直查（自己发 5353 查询，不依赖 adb mdns）-> 并发扫端口

if (-not ('AdbNet' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Threading.Tasks;

public class AdbNet
{
    public static int[] ScanFast(string ip, int from, int to, int timeoutMs, int perChunk, int workers)
    {
        List<int> rangesStart = new List<int>();
        for (int s = from; s <= to; s += perChunk) { rangesStart.Add(s); }
        List<int> all = new List<int>();
        int cursor = 0;
        object gate = new object();
        int n = Math.Min(workers, rangesStart.Count);
        Parallel.For(0, n, delegate(int w)
        {
            while (true)
            {
                int start = -1;
                lock (gate)
                {
                    if (cursor >= rangesStart.Count) { return; }
                    start = rangesStart[cursor];
                    cursor++;
                }
                int end = Math.Min(to, start + perChunk - 1);
                int[] open = ScanChunk(ip, start, end, timeoutMs);
                if (open.Length > 0)
                {
                    lock (gate) { all.AddRange(open); }
                }
            }
        });
        all.Sort();
        return all.ToArray();
    }

    public static bool Probe(string ip, int port, int timeoutMs)
    {
        TcpClient c = null;
        try
        {
            c = new TcpClient();
            IAsyncResult ar = c.BeginConnect(ip, port, null, null);
            if (!ar.AsyncWaitHandle.WaitOne(timeoutMs, false)) { return false; }
            c.EndConnect(ar);
            return c.Connected;
        }
        catch { return false; }
        finally { if (c != null) { try { c.Close(); } catch { } } }
    }

    public static int[] ScanChunk(string ip, int from, int to, int timeoutMs)
    {
        List<Socket> socks = new List<Socket>();
        List<int> ports = new List<int>();
        List<IAsyncResult> ars = new List<IAsyncResult>();
        IPAddress addr = IPAddress.Parse(ip);
        for (int p = from; p <= to; p++)
        {
            Socket s = null;
            try
            {
                s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
                s.Blocking = false;
                IAsyncResult ar = s.BeginConnect(new IPEndPoint(addr, p), null, null);
                socks.Add(s);
                ports.Add(p);
                ars.Add(ar);
            }
            catch
            {
                if (s != null) { try { s.Close(); } catch { } }
            }
        }
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (DateTime.UtcNow < deadline)
        {
            bool allDone = true;
            for (int i = 0; i < ars.Count; i++)
            {
                if (!ars[i].AsyncWaitHandle.WaitOne(0, false)) { allDone = false; break; }
            }
            if (allDone) { break; }
            System.Threading.Thread.Sleep(5);
        }
        List<int> open = new List<int>();
        for (int i = 0; i < ars.Count; i++)
        {
            try
            {
                if (ars[i].AsyncWaitHandle.WaitOne(0, false)) { socks[i].EndConnect(ars[i]); open.Add(ports[i]); }
            }
            catch { }
            try { socks[i].Close(); } catch { }
        }
        return open.ToArray();
    }

    public static string[] MdnsQuery(string service, int timeoutMs)
    {
        List<string> found = new List<string>();
        Socket sock = null;
        try
        {
            sock = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            sock.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            sock.Bind(new IPEndPoint(IPAddress.Any, 5353));
            try
            {
                sock.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership,
                    new MulticastOption(IPAddress.Parse("224.0.0.251")));
            }
            catch { }
            byte[] q = BuildQuery(service);
            sock.SendTo(q, new IPEndPoint(IPAddress.Parse("224.0.0.251"), 5353));
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            byte[] buf = new byte[4096];
            while (true)
            {
                int remain = (int)(deadline - DateTime.UtcNow).TotalMilliseconds;
                if (remain <= 0) { break; }
                sock.ReceiveTimeout = remain;
                EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                int n = 0;
                try { n = sock.ReceiveFrom(buf, ref from); }
                catch (SocketException) { break; }
                string ip = ((IPEndPoint)from).Address.ToString();
                foreach (int port in ParsePorts(buf, n))
                {
                    string addr = ip + ":" + port.ToString();
                    if (!found.Contains(addr)) { found.Add(addr); }
                }
            }
        }
        catch { }
        finally { if (sock != null) { try { sock.Close(); } catch { } } }
        return found.ToArray();
    }

    private static byte[] BuildQuery(string service)
    {
        List<byte> body = new List<byte>();
        foreach (string label in service.Split('.'))
        {
            if (label.Length == 0) { continue; }
            byte[] lb = System.Text.Encoding.ASCII.GetBytes(label);
            body.Add((byte)lb.Length);
            body.AddRange(lb);
        }
        body.Add(0);
        List<byte> pkt = new List<byte>();
        pkt.AddRange(new byte[] { 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 });
        pkt.AddRange(body);
        pkt.AddRange(new byte[] { 0, 12, 0, 1 });
        return pkt.ToArray();
    }

    private static int SkipName(byte[] d, int pos)
    {
        while (pos < d.Length)
        {
            int len = d[pos];
            if (len == 0) { return pos + 1; }
            if ((len & 0xC0) == 0xC0) { return pos + 2; }
            pos += 1 + len;
        }
        return pos;
    }

    private static List<int> ParsePorts(byte[] d, int n)
    {
        List<int> ports = new List<int>();
        if (n < 12) { return ports; }
        int qd = (d[4] << 8) | d[5];
        int an = (d[6] << 8) | d[7];
        int ns = (d[8] << 8) | d[9];
        int ar = (d[10] << 8) | d[11];
        int pos = 12;
        for (int i = 0; i < qd; i++)
        {
            pos = SkipName(d, pos);
            pos += 4;
            if (pos >= n) { return ports; }
        }
        int total = an + ns + ar;
        for (int i = 0; i < total; i++)
        {
            if (pos + 10 > n) { break; }
            pos = SkipName(d, pos);
            if (pos + 10 > n) { break; }
            int type = (d[pos] << 8) | d[pos + 1];
            int rdlen = (d[pos + 8] << 8) | d[pos + 9];
            int rdata = pos + 10;
            if (type == 33 && rdlen >= 6 && rdata + 6 <= n)
            {
                int port = (d[rdata + 4] << 8) | d[rdata + 5];
                if (port > 0) { ports.Add(port); }
            }
            pos = rdata + rdlen;
        }
        return ports;
    }
}
'@
}

function Invoke-PortScanRange {
    # 分片扫描（片内多工作线程并发），每片结束回调一次，方便 GUI 刷进度、DoEvents 保活
    param([string]$IP, [int]$From, [int]$To, [int]$SliceSize = 5000, [int]$PerChunk = 400, [int]$Workers = 8, [int]$TimeoutMs = 150, [scriptblock]$OnSlice)
    for ($s = $From; $s -le $To; $s += $SliceSize) {
        $e = [Math]::Min($To, $s + $SliceSize - 1)
        if ($OnSlice) { & $OnSlice $s $e }
        $hit = @()
        try { $hit = @([AdbNet]::ScanFast($IP, $s, $e, $TimeoutMs, $PerChunk, $Workers)) } catch { $hit = @() }
        if ($hit.Count -gt 0) { return $hit }
    }
    return @()
}

function Get-AdbPortsByMdns {
    param([int]$TimeoutMs = 1500)
    if (-not ('AdbNet' -as [type])) { return @() }
    try { return @([AdbNet]::MdnsQuery('_adb-tls-connect._tcp.local', $TimeoutMs)) } catch { return @() }
}

function Test-HostUp {
    # 扫描前先确认这台设备在网（否则白扫十几秒）
    param([string]$IP, [int]$TimeoutMs = 700)
    try {
        $p = New-Object System.Net.NetworkInformation.Ping
        $r = $p.Send($IP, $TimeoutMs)
        if ($r -and $r.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) { return $true }
    } catch { }
    try {
        $n = Get-NetNeighbor -IPAddress $IP -ErrorAction SilentlyContinue |
            Where-Object { $_.State -ne 'Unreachable' -and $_.LinkLayerAddress -and $_.LinkLayerAddress -ne '00-00-00-00-00-00' }
        if ($n) { return $true }
    } catch { }
    return $false
}

function Resolve-AdbTarget {
    # 给定手机 IP（可以是 ip:port），返回可用的 adb 序列号 ip:port；找不到返回空串
    param([string]$IP, [scriptblock]$OnStatus)
    if (-not $IP) { return '' }
    $IP = ([string]$IP).Trim()
    if ($IP -match '^(\d{1,3}(?:\.\d{1,3}){3}):\d+$') { $IP = $Matches[1] }
    if ($IP -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return '' }

    $say = { param($m) if ($OnStatus) { & $OnStatus $m } }

    # 1) 历史端口 / 5555 先快试（多数情况端口没变，省时间）
    $cands = @()
    foreach ($h in (Get-TargetHistory)) { if ($h.ip -eq $IP -and $h.connPort -gt 0) { $cands += [int]$h.connPort } }
    $cands += 5555
    foreach ($p in ($cands | Select-Object -Unique)) {
        & $say ('先试 ' + $IP + ':' + $p)
        if ([AdbNet]::Probe($IP, [int]$p, 600)) {
            $hit = Connect-AdbTarget -Target ($IP + ':' + $p) -WaitMs 4000
            if ($hit) { Save-Target $hit; return $hit }
        }
    }

    # 2) mDNS 直查（无线调试开着时 _adb-tls-connect 会一直广播）
    & $say 'mDNS 查询中…'
    foreach ($a in (Get-AdbPortsByMdns -TimeoutMs 1500)) {
        if ($a -notlike ($IP + ':*')) { continue }
        & $say ('mDNS 发现 ' + $a)
        $hit = Connect-AdbTarget -Target $a -WaitMs 4000
        if ($hit) { Save-Target $hit; return $hit }
    }

    # 3) 并发扫端口（Android 无线调试的连接端口基本落在 30000-49999）
    $hostUp = Test-HostUp -IP $IP
    if (-not $hostUp) { & $say ($IP + ' 没回应 ping/ARP，只扫主区间试试。') }
    $ranges = @(@(30000, 49999), @(50000, 60999), @(10000, 29999))
    $rangeNo = 0
    foreach ($r in $ranges) {
        $rangeNo++
        if (-not $hostUp -and $rangeNo -gt 1) { break }
        $end = [int]$r[1]
        $cur = [int]$r[0]
        while ($cur -le $end) {
            $sliceCb = {
                param($s, $e)
                if ($OnStatus) { & $OnStatus ('扫描 ' + $s + '-' + $e + '…') }
            }
            $ports = @(Invoke-PortScanRange -IP $IP -From $cur -To $end -OnSlice $sliceCb)
            if ($ports.Count -eq 0) { break }
            $next = $cur
            foreach ($p in $ports) {
                # 记录推进位置：即使这个开放端口不是 adb，也不重复扫
                if ($p + 1 -gt $next) { $next = $p + 1 }
                & $say ('命中 ' + $IP + ':' + $p + '，正在握手…')
                $hit = Connect-AdbTarget -Target ($IP + ':' + $p) -WaitMs 1500
                if ($hit) { Save-Target $hit; return $hit }
            }
            if ($next -le $cur) { $next = $cur + 1 }
            $cur = $next
        }
    }
    return ''
}

# ---------- remembered target & history (wifi.json next to this script) ----------
# wifi.json 结构：
#   target   上次成功连接的地址（兼容旧版，保留）
#   history  配对/连接历史，按最近使用排序，最多 12 条
#            [{ ip, connPort, pairPort, updated }]
#   updated / note  说明性字段

function Get-WifiConfigPath { return (Join-Path $PSScriptRoot 'wifi.json') }

function Read-WifiConfig {
    $p = Get-WifiConfigPath
    if (-not (Test-Path $p)) { return $null }
    try { return (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Write-WifiConfig {
    param($Obj)
    try {
        $json = $Obj | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText((Get-WifiConfigPath), $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Get-SavedTarget {
    $o = Read-WifiConfig
    if (-not $o) { return '' }
    $t = [string]$o.target
    if ($t -match '^\d{1,3}(\.\d{1,3}){3}:\d+$') { return $t }
    return ''
}

function Get-TargetHistory {
    # 返回按最近使用排序的历史设备，元素含 ip / connPort / pairPort / updated
    $o = Read-WifiConfig
    $out = @()
    if (-not $o -or -not $o.history) { return $out }
    foreach ($h in @($o.history)) {
        if (-not $h -or -not $h.ip) { continue }
        if ("$($h.ip)" -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { continue }
        $upd = $h.updated
        if ($upd -is [datetime]) { $upd = $upd.ToString('s') }
        $out += [pscustomobject]@{
            ip       = [string]$h.ip
            connPort = [int]$h.connPort
            pairPort = [int]$h.pairPort
            updated  = [string]$upd
        }
    }
    return $out
}

function Add-TargetHistory {
    param(
        [string]$Target,
        [ValidateSet('conn', 'pair')][string]$Kind = 'conn'
    )
    if (-not $Target) { return }
    $Target = $Target.Trim()
    if ($Target -notmatch '^(\d{1,3}(?:\.\d{1,3}){3}):(\d{1,5})$') { return }
    $ip = $Matches[1]
    $port = [int]$Matches[2]

    $list = @(Get-TargetHistory)
    $now = (Get-Date -Format 's')
    $hit = $null
    foreach ($h in $list) { if ($h.ip -eq $ip) { $hit = $h; break } }

    $merged = @()
    if ($hit) {
        if ($Kind -eq 'conn') { $hit.connPort = $port } else { $hit.pairPort = $port }
        $hit.updated = $now
        $merged += $hit
    } else {
        $e = [pscustomobject]@{ ip = $ip; connPort = 0; pairPort = 0; updated = $now }
        if ($Kind -eq 'conn') { $e.connPort = $port } else { $e.pairPort = $port }
        $merged += $e
    }
    foreach ($h in $list) { if ($h.ip -ne $ip) { $merged += $h } }
    if ($merged.Count -gt 12) { $merged = @($merged[0..11]) }

    $o = Read-WifiConfig
    $prevTarget = if ($o -and $o.target) { [string]$o.target } else { '' }
    $rows = @()
    foreach ($m in $merged) {
        $rows += [ordered]@{ ip = $m.ip; connPort = $m.connPort; pairPort = $m.pairPort; updated = $m.updated }
    }
    $cfg = [ordered]@{
        target  = $(if ($Kind -eq 'conn') { $Target } else { $prevTarget })
        updated = $now
        history = $rows
        note    = 'scrcpy-console 无线配对历史（history 可整段删除；端口重启手机会变，变了解析到新端口即可）'
    }
    Write-WifiConfig $cfg
}

function Remove-TargetHistory {
    param([string]$IP)
    if (-not $IP) { return }
    $IP = $IP.Trim()
    $list = @(Get-TargetHistory)
    $kept = @()
    foreach ($h in $list) { if ($h.ip -ne $IP) { $kept += $h } }
    if ($kept.Count -eq $list.Count) { return }

    $o = Read-WifiConfig
    $prevTarget = if ($o -and $o.target) { [string]$o.target } else { '' }
    if ($prevTarget -like "$IP`:*") { $prevTarget = '' }
    $rows = @()
    foreach ($m in $kept) {
        $rows += [ordered]@{ ip = $m.ip; connPort = $m.connPort; pairPort = $m.pairPort; updated = $m.updated }
    }
    $cfg = [ordered]@{
        target  = $prevTarget
        updated = (Get-Date -Format 's')
        history = $rows
        note    = 'scrcpy-console 无线配对历史（history 可整段删除；端口重启手机会变，变了解析到新端口即可）'
    }
    Write-WifiConfig $cfg
}

function Save-Target {
    param([string]$Target)
    if (-not $Target -or $Target -notmatch '^\d{1,3}(\.\d{1,3}){3}:\d+$') { return }
    Add-TargetHistory -Target $Target -Kind 'conn'
}

# ---------- standalone CLI ----------

if ($Mdns) {
    Write-Host '--- mdns services ---'
    foreach ($s in (Get-MdnsServices)) {
        Write-Host ("{0}`t{1}`t{2}" -f $s.Name, $s.Type, $s.Address)
    }
    Write-Host ('pairing  = ' + (Get-PairingTarget))
    Write-Host ('connect  = ' + (Get-ConnectionTarget))
    Write-Host ('saved    = ' + (Get-SavedTarget))
}
if ($Pair) {
    $r = Invoke-AdbPair -Target $Pair -Code $Code
    Write-Host ('pair ok=' + $r.ok)
    Write-Host $r.msg
}
if ($Connect) {
    $c = Connect-AdbTarget -Target $Connect
    Write-Host ('connect ok=' + [bool]$c + '  serial=' + $c)
    if ($c) { Save-Target $c }
}
if ($History) {
    Write-Host '--- 配对历史 ---'
    $h = @(Get-TargetHistory)
    if ($h.Count -eq 0) { Write-Host '(空)' }
    foreach ($x in $h) {
        $cp = if ($x.connPort -gt 0) { "$($x.connPort)" } else { '-' }
        $pp = if ($x.pairPort -gt 0) { "$($x.pairPort)" } else { '-' }
        Write-Host ("{0}`t连接端口 {1}`t配对端口 {2}`t上次 {3}" -f $x.ip, $cp, $pp, $x.updated)
    }
}
if ($HistoryRemove) {
    Remove-TargetHistory -IP $HistoryRemove
    Write-Host ('已删除历史: ' + $HistoryRemove)
}
if ($FindPort) {
    $t = Resolve-AdbTarget -IP $FindPort -OnStatus { param($m) Write-Host $m }
    Write-Host ('resolve = ' + $t)
}
