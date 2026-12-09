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
