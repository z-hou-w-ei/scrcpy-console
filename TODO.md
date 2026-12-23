# 待优化（TODO）

按优先级从高到低排列。每条都附上现状、预期与实现方向，方便哪天捡起来直接动手。

---

## 1. 托盘图标存在时，双击桌面快捷方式应唤出已运行的程序 —— **已实现**

**现状（实现前）**：`src/scrcpy-gui.ps1` 用 `Global\ScrcpyConsoleGuiMutex` 做单实例保护，第二次启动拿不到互斥体就直接 `exit`，看起来就是"双击没反应"。

**实现做法**：

* 先创建（或打开）命名事件 `Global\ScrcpyConsoleShowPanel`（AutoReset），再抢互斥体——这样第二次启动一定能找到通知通道
* 第二次启动：给事件 `Set()` 后自己退出（实测 0.6 秒退场）
* 已有实例用一个 800ms 轮询的 WinForms Timer 检查事件，收到就调用现成的 `Show-Panel`，把面板 `Show` + `ShowWindow(SW_RESTORE)` + `SetForegroundWindow`
* 只唤面板，不重放 `--auto`/`--wifi`，避免二次启动把已有会话重连一次
* 退出时 `Stop` + `Dispose` 该 Timer 与事件句柄

**验收**：托盘里有实例 → 双击桌面图标 → 面板弹到前台且状态栏文案不变；连续双击多次不产生额外进程（已隔离测试通过，trace 里可看到 `wake: show panel from second launch`）。

---

## 2. 低亮投屏已实现（记录实测口径，供后续维护）

**实现**：`src/brightness.ps1`（`Save-BrightnessSession` / `Apply-DimBrightness` / `Restore-Brightness` / `Repair-BrightnessIfStuck`），控制台面板「低亮投屏」勾选框，托盘「恢复屏幕亮度」，连接前记录 → 置 0，断开/退出/看门狗/启动自愈均还原。

**实测结论（Meizu 20 Pro，Android 16）**：

* **`settings put system screen_brightness` 在这台 ROM 上无效**：写 0 后 `dumpsys display` 的 `mScreenBrightness` 仍是 `1.0`（面板没变暗）。真正生效的是 `cmd display set-brightness 0.0`（1.0 → 0.0）。因此主路径改成 cmd display，settings 仅作老设备兜底。
* 纯亮度调节 **不会**新增 dim/scrim 图层，`screencap` 内容照常（平均亮度 42/255），所以不存在遮挡导致的触控失灵
* 面板下限约 2.5 尼特（`mBacklight 0.00342 → mNits 2.549`），`mEvenDimmerEnabled=false`，极暗通道不可用
* 会话记录同时保存 `applied`（0..1 实际输出）与 settings 的 `mode/value`；真机往返 `1.0/2047 → 0/1 → 1.0/2047`

**输入法补充**：强关投屏/强杀看门狗后可能停在美式键盘，已加 `ime-watch.ps1 -Restore` 与看门狗退出前自还原。

**仍待决策**：是否再验 scrcpy 的 `-S`（面板断电）。用户明确暂不实验，怕设备出问题。

---

## 3. 无线端口每次开启都会变 —— **已实现（端口自愈 + 地址历史）**

**现状（实现前）**：无线调试的连接端口每次开关都随机变，`wifi.json` 里记的地址必然过期；`adb mdns services` 在多网卡 / 移动热点环境下经常返回空，面板「自动发现」基本靠手抄手机屏幕。

**实现做法**（`src/wifi-pair.ps1` + `src/scrcpy-gui.ps1`）：

* `AdbNet`（内嵌 C#）：TCP 探测 / 异步并发扫描 / 直接发 mDNS 查询（向 224.0.0.251:5353 发 PTR 查询并解析应答里的 SRV 端口，绕开 `adb mdns`）
* `Resolve-AdbTarget -IP`：三级递进 —— ① 历史端口与 5555 快试；② mDNS 直查 1.5 秒；③ 并发扫 `30000-49999`（8 工作线程 × 400 端口/块），命中端口逐个 `adb connect` 校验，成功即写回历史
* `Test-HostUp`：ping + ARP 先判断设备在网，不回 ping 时就只扫主区间，避免白扫
* 界面：主界面「连接」第 3.5 步、配对对话框「自动发现」「配对并连接」「仅连接」失败后都会自动嗅探；扫描期间用 `DoEvents` 刷进度，不假死
* 地址历史：`wifi.json` 存 `history[]`（同 IP 合并连接/配对端口、按最近使用排序、上限 12 条），地址框下拉列表支持点选填入、右侧 `×` 删除

**实测口径**：

* 本机回环放了假监听端口 41234，`Resolve-AdbTarget` 能扫到并正确识别；回环上有 9 个假开放端口的最坏情况约 30 秒（每个假端口要花 1.5 秒验证）
* 真实场景扫 2 万端口 5–10 秒；每 5000 端口刷一次「扫描 30000-34999…」
* mDNS 5353 可正常绑定，DNS 报文解析通过（当时手机不在线，无应答属正常）

**已知限制**：配对端口（`adb pair` 用的那个）无法嗅探——配对弹窗关闭后手机既不监听也不广播，仍需手抄；手机上 IP 若被 DHCP 换掉，需要先手填新 IP 再扫。

**IP 变更补充（同日）**：实测手机 IP 从 `.176` 变成 `.224` 后只按历史 IP 扫是找不到的。`Find-AdbDevice` 改为三级：提示 IP 完整嗅探 → mDNS 任意应答 → **ARP 邻居表遍历**（`Get-NetNeighbor` + `arp -a` 兜底，排除网关/广播/空 MAC），候选按「同网段设备数升序」排序（热点只有一台设备，家庭路由几十台），每台先快试历史端口与 5555，再挑前 3 台扫主区间。另：`Test-HostUp` 为假时直接跳过扫描，省掉对已下线 IP 的白扫。

---

## 4. 误点「自动发现」后取消不掉 —— **已实现（可中断扫描）**

**现状（实现前）**：`Find-AdbDevice` / `Resolve-AdbTarget` 在 UI 线程上同步跑完整轮扫描（单目标实测 15.8 秒，多候选更久）。期间只有 `DoEvents` 在派发消息，点「取消」的点击虽然进得来，但处理函数里直接 `$dlg.Close()`，等于在扫描栈中间把控件释放掉，后续回调往已销毁的控件写文本 —— 表现就是"点了没反应、窗口卡死"。

**实现做法**：

* `wifi-pair.ps1` 新增取消令牌 `New-CancelFlag` / `Test-Cancelled`（用哈希表，保证在 scriptblock 与事件回调之间是引用语义），并给 `Connect-AdbTarget` / `Invoke-PortScanRange` / `Resolve-AdbTarget` / `Find-AdbDevice` 全部加 `-Cancel`
* 检查点铺在每个循环入口、每片端口扫描前后、每次 `adb connect` 轮询里；`Connect-AdbTarget` 轮询 600ms → 250ms，`Invoke-PortScanRange` 片大小 5000 → 2000（单片约 150–250ms），把"最坏等待"压到一片之内
* GUI：`$script:pairCancel` / `$script:pairBusy`；扫描期间「自动发现 / 配对并连接 / 仅连接」置灰、`取消` 保持可用；**忙碌时「取消」只置取消位并提示"正在取消…"，绝不 Close**，由扫描方在下一个检查点退出后收尾并恢复按钮
* 进度回调改为限频 120ms 的 `DoEvents`（原来每次都来一次，重入过密反而拖慢），取消后文案显示「已取消自动发现」
* 关窗（按 X）时也置取消位，避免残留扫描继续跑

**实测**：

* 函数级：896ms 置取消位 → 2457ms 返回（含不可中断的 1.5s mDNS 查询）；同一目标不取消要 15803ms
* 对话框级（真实 `Show-PairDialog` 源码 + 打桩慢扫描驱动）：点「取消」→ **144ms** 退出，按钮恢复，状态行「已取消自动发现」
* 真实 app 冒烟：对话框正常打开、「自动发现」走 mDNS 快路找到 `192.168.137.224:41437`、「取消」正常关闭，无异常

**踩坑记录**：用 `[System.IO.File]::WriteAllText` 不带 BOM 回写 `scrcpy-gui.ps1`，PowerShell 5.1 会按 ANSI 读，中文注释乱码导致脚本启动即退出（现象是双击无反应、trace 不更新）。改这几个脚本必须保持 **UTF-8 带 BOM**。

---
## 5. 「恢复屏幕亮度」不生效 —— **已实现（唤醒 + 手动模式 + 回读校验）**

**现状（实现前）**：断开投屏后手机屏幕停在最暗档，看着像全黑；托盘「恢复屏幕亮度」也救不回来，而 `brightness.ps1 -Restore` 还打印 `restored = True`（假成功）。

**实测出的两条硬规律**（Meizu 20 Pro / Android 16，均可复现）：

* **屏幕熄灭时写亮度完全不生效**：`dumpsys display` 里 `state OFF` 时，`cmd display set-brightness 0.0` 之后的写入全被丢弃，`mScreenBrightness` 一直停在 0.0；`KEYCODE_WAKEUP` 点亮后再写立刻生效（0.5 → 0.49999997）。断开投屏时手机往往已经锁屏，所以旧代码的还原是"写了等于没写"。
* **自动亮度会在 1 秒内覆盖写入**：`screen_brightness_mode=1` 时写 0.9，读回 0.0；切到 mode=0 后写 0.6，1.5 秒与 4.5 秒读回都是 0.6。也就是说压暗/还原都必须先临时切手动。
* 顺带发现：亮度是斜坡爬到目标的（约 0.087/秒），写后立刻读会读到中间值，所以校验要等 1 秒以上，判据用「> 0.05 即不是全黑」而不是精确相等。

**实现做法**：

* `Get-OnlineSerials` / `Get-AnySerial` 改为只认 `adb devices` 里 `device` 状态的机子：无线调试端口变了老 serial 失效时，自动落到当前在线的那台
* 新增 `Get-ScreenState`（解析 `dumpsys display` 的 `state ON|OFF`）与 `Enable-Screen`（灭屏就 `KEYCODE_WAKEUP`，只点亮不滑动解锁，最多 2 次）
* `Apply-DimBrightness` 先唤醒 → 切 mode 0 → 写 0.0 并回读校验（4 次）
* `Restore-Brightness` 重写：唤醒 → 切 mode 0 → 写回记录值 → 回读校验（3 次）→ 仍不行就 `cmd display reset-brightness-configuration` 兜底 → 最后按记录写回原 mode；如果写回自动亮度后实测又变成全黑（暗环境下自动亮度自己算到底），退回手动 + 原值，保证拿起来能看清
* 没有 `brightness-session.json` 时**不碰任何亮度和模式设置**（避免没开过低亮的人被莫名关掉自动亮度）；设备不在线时保留记录，下次连上或下次启动再还原
* GUI：`Stop-DimBrightness` 返回是否真的还原成功；托盘「恢复屏幕亮度」按结果显示不同提示，失败时再跑一次 `Repair-BrightnessIfStuck`；`Repair-BrightnessIfStuck` 只在屏幕本来就亮着时动手（屏灭时去"修"等于替用户点亮手机）

**实测**：

| 场景 | 压暗前 | 压暗后 | 还原后 |
|---|---|---|---|
| 手动亮度，还原时屏幕已熄 | 0.0728 | 0.0 | 0.0728（顺带把屏幕唤醒了） |
| 自动亮度，还原时屏幕已熄 | 1.0 | 0.0 | 1.0，mode 回到 1 |

两条路径都验证了 `settings` 里的原值一并写回（150 / 2047），session 文件在成功后删除。

---

## 6. 无线配对少敲键盘（自动填地址 + 回车配对） —— **已实现**

**现状（实现前）**：配对要手抄手机上那串 `IP:端口`，再抄 6 位码，两处都得对着屏幕核对。

**实现做法**：

* 手机开着「使用配对码配对设备」弹窗时会广播 `_adb-tls-pairing`，所以配对窗口 `Add_Shown` 后立刻抓一次 mDNS（`BeginInvoke` 排到 WinForms 初始焦点分配之后），命中就填「配对地址」并把光标放到「配对码」；2 秒轮询兜住晚到的广播
* `$dlg.AcceptButton = 配对并连接`、`$dlg.CancelButton = 取消` —— 敲完 6 位直接回车即配对，Esc 取消（扫描中 Esc 只置取消位，不会关窗）
* 没收到广播时焦点留在「配对地址」让人手填；已有地址（手填/历史）时焦点直接落在配对码

**实测**：真机开配对窗口 → 3 个输入框就位、连接地址按历史自动填、状态行「已发现 配对: 未广播 / 连接: …」（手机当时没开配对弹窗，属预期）；打桩环境验证 `Shown → BeginInvoke → Focus` 确实能把焦点落到指定输入框（`焦点=t2  FILLED-BY-ADB  ContainsFocus=True`）。

**为什么不做二维码配对**：二维码方向反了——手机扫完是**手机去连电脑**的端口，电脑侧要跑 SPAKE2(edwards25519)+HKDF+AES-GCM 的配对服务端。adb 37.0.1 二进制里连 `WIFI:T:ADB` 字符串都没有（`pair` 只有客户端 `HOST[:PORT] [CODE]`），Android Studio 是自带一套 Java 实现才做到的；.NET 连 curve25519 原语都没有，PowerShell 脚本里实现不了。

---
## 7. 无线投屏时热点改名 scrcpy / 12345678，断开还原 —— **已实现**

**需求**：用无线投屏时自动把移动热点开起来并把名称/密码改成 `scrcpy` / `12345678`，手机直接连这个 SSID；结束投屏时把名称密码改回去，并恢复原来的开关状态（原来是开的就还开着，原来是关的就关掉）。

**实现做法**（`src/hotspot.ps1` + `src/scrcpy-gui.ps1`）：

* `hotspot.ps1` 新增两个动作：
  * `prepare -Ssid scrcpy -Passphrase 12345678`：先读当前 `TetheringOperationalState` 和 `GetCurrentAccessPointConfiguration()` 的 SSID/密码，写进 `hotspot-session.json`（**只在第一次写**，避免上次残留的 scrcpy 覆盖真正的原值）；名称或密码不一致时先停热点（热着改名会把已连手机踢下线，也容易写不进去），再 `ConfigureAccessPointAsync` 并回读校验，最后确保热点为 `On`
  * `restore`：读会话文件 → 先停热点 → 名称/密码写回原值 → 按 `WasOn` 决定重新开启还是保持关闭 → 删除会话文件
  * 另加 `info -Quiet`（机读输出 `state=` / `ssid=` / `pass=`），`status` 的非静默输出也带上名称密码
* `scrcpy-gui.ps1`：`Confirm-WifiHotspot` 改为先 `info` 记录原状态再 `prepare`，之后轮询到 `On` 才继续找设备；`Restore-Hotspot` 改为调 `restore`（不再只处理"本次是我们开的"）；控制台启动时若发现 `hotspot-session.json` 残留（上次被强杀/断电），后台异步还原一次，不阻塞界面
* 无线复制/配对/连接/看门狗/退出这几条结束路径都走同一个 `Restore-Hotspot`，只还原一次

**实测（Meizu 20 Pro 无关，纯 Windows 侧；本机 IP 走以太网）**：

| 场景 | prepare 后 | restore 后 | 耗时 |
|---|---|---|---|
| 原本热点关闭（zhou12234 / Zhou1234234zhou） | On，scrcpy / 12345678 | Off，zhou12234 / Zhou1234234zhou | 2s / 3s |
| 原本热点开着 | On，scrcpy / 12345678 | **On**，zhou12234 / Zhou1234234zhou | 3s / 3s |

会话文件在 restore 成功后删除；`ConfigureAccessPointAsync` 单次写入 14ms，不需要管理员权限（Win10 2004+ 的 `GetCurrentAccessPointConfiguration` 才有读回接口，Win11 实测可用）。

**注意**：`hotspot.ps1` 等其他脚本必须保持 **UTF-8 带 BOM**，否则 PowerShell 5.1 按 ANSI 读会把中文注释读坏。
## 8. 单文件 exe + 切到无线自动开热点 —— 已实现

**需求**：把整个投屏控制台打成一个可独立运行的单文件（双击即用，热点改名也做在里面）；并且打开无线投屏面板时（切到「无线 WiFi」）就自动打开移动热点、改名 scrcpy / 12345678，结束时还原。

**实现做法**：

* `src/launcher/SingleFileHost.cs` + `tools/build-single.ps1`：csc 把所有运行文件作为嵌入资源打进一个 winexe（约 25MB），启动时解包到 `%LOCALAPPDATA%\ScrcpyConsole\app\<构建号>\`，再用系统自带的 Windows PowerShell 5.1 无窗口拉起 `scrcpy-gui.ps1`；支持 `--wifi` / `--auto` 参数透传。
* 用户状态目录 `%LOCALAPPDATA%\ScrcpyConsole\data\`（脚本认 `SCRCPY_DATA_DIR`）：`wifi.json`、`hotspot-session.json`、`brightness-session.json`、`gui-trace.log` 都在这里，升级换版本不丢；老版本放在 app 根目录的状态文件首次启动时自动搬过来，旧版本目录与根目录残留的静态文件自动清理。
* 升级不再覆盖正在被占用的 `adb.exe`：每个构建号一个目录，新版本解到新目录。
* `scrcpy-gui.ps1`：`rbWifi.CheckedChanged` → `Start-HotspotPrepare`（`Start-Process` 后台跑 `hotspot.ps1 -Action prepare`，定时器 500ms 轮询进程结束再回读状态，界面不卡）；切回 USB 触发 `Restore-Hotspot`；`Confirm-WifiHotspot` 改成「已准备过就等它 / 没准备就现在开始」，`Restore-Hotspot` 先等后台 prepare 结束（超时 12s 就杀掉）再还原。

**实测**：

| 操作 | 结果 |
|---|---|
| 面板切到「无线 WiFi」 | 2s 后热点 `On`，`scrcpy / 12345678`，状态栏「移动热点已就绪…」 |
| 切回「USB 有线」/ 关面板 | 热点恢复原名称、原密码、原开关状态（原本 Off 就 Off） |
| 单文件版 `手机投屏.exe` | 解包 25 个文件、控制台正常出面板，热点流程同上 |
| 升级（构建号变化） | 解到新目录，data 目录保留，旧版本目录被清理，无 adb 文件锁报错 |
