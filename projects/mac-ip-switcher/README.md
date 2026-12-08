# IP 快捷设置（网络工程师综合工作台）

面向现场网络与运维工程师的原生 macOS 菜单栏与综合排障工作台。**2.0.0（构建 6）** 在完整保留 1.3.0 有线 IPv4 切换、无网关直连、DHCP、预设、临时静态路由与核对恢复能力的基础上，扩展为「**网卡与路由 + PingTop 多目标监控 + MTR 路径诊断 + Nmap 端口核验 + 一键联合取证**」五合一原生工作台（`⌘1`～`⌘5`），并针对无 `sudo` 权限与离线无 Homebrew 工具环境提供了原生免密底层引擎与安全兜底。

## 能力总览与菜单栏入口

- **菜单栏快速入口（`QuickEntry`）**：点击状态栏网络图标（或全局快捷键默认 `⌃⌥⌘I`，可在齿轮菜单切换 `⌃⌥⌘J`/`⌃⌥⌘K` 或关闭）即可查看当前有线服务、BSD 接口名和运行 IPv4；直接点击最近 2 个预设进入确认页，也可通过 `PingTop` / `MTR` / `Nmap` / `联合取证` 按钮直达对应模块，或点击「打开工作台」进入完整界面。
- **独立 5 页签工作台（`网络工程师综合工作台`，默认 `1080×720`、最小 `676×520`）**：支持顶部页签切换与 `⌘1`～`⌘5` 键盘快捷键，各模块围绕目标主机/网段与绑定出接口进行跨页签无缝流转。

| 快捷键 | 页签 | 核心定位 | 关键能力与跨页签联动 |
| --- | --- | --- | --- |
| `⌘1` | **网卡与路由** | 继承并完整保留 1.3.0 有线 IPv4 与受管临时路由能力 | 手动无网关静态 IPv4 / DHCP、按网卡预设、单条受管临时路由（`/1`～`/32` + 直连下一跳）、预览/授权/回读时间线、一键恢复、通过「快捷诊断」把当前目的/网关/下一跳送去 `PingTop` / `MTR` / `Nmap` / `联合取证` |
| `⌘2` | **PingTop** | 多目标批量 ICMP 监控与 `gping` 实时延迟曲线 | 批量导入 IP / RFC 1123 主机名 / CIDR（最大 `/22`，列表展开上限 16,384）、`hosts.txt` 导入、`fping -a -g` 在线发现（缺 `fping` 自动切内置 ICMP 扫网）、Welford 在线统计（`Min/Avg/Max/StdDev/Loss%`）、Swift Charts 多目标曲线与超时 `×` 标记、行内趋势微图、搜索/排序/导出 |
| `⌘3` | **MTR 路径** | 逐跳路径发现、周期采样与误判自动归因 | `100 轮报告模式` / `持续模式`、可选 PTR 反查、各跳 `Best–Avg–Wrst` 延迟区间条、自动识别「中间跳 ICMP 限速」与「端到端路径劣化」、右键跳点送往其他模块、等效 CLI 复制与报告导出 |
| `⌘4` | **Nmap 端口** | 关键业务端口核验与主机发现 | 模板（运维常用 `22,443,10050` / 网络设备 / Web 常用 / `-sn` / 自定义）、可选 `-sV` 服务版本识别、大范围扫描安全分级拦截、缺失 `nmap` 时自动切内置非阻塞 TCP Connect / ICMP 发现兜底、报告导出 |
| `⌘5` | **联合取证** | 四步自动化串联排查与证据归因报告 | 串行采集 ICMP 存活与抖动 → 逐跳路径与限速识别 → 关键端口状态 → 四层综合结论与三类误判排查，附带本机默认出口与接口快照、等效 CLI 复核命令及 Markdown / JSON / CSV 导出 |

---

## 一、`⌘1` 网卡与路由（完整继承 1.3.0 现场能力）

1. **有线 IPv4 配置与预设**：仅通过 System Configuration 对选中的有线 Ethernet 服务写入配置，支持无网关静态 IPv4、DHCP、按服务与网络位置保存的预设及历史恢复点（`previousIPv4Configurations`）。
2. **默认出口保护与运行态观察**：若选定网卡正在承载内核 IPv4 默认出口或默认出口未知，阻止对该网卡的 IPv4 改写。授权后观察窗口约 12 秒（单项系统读取 `ReadGate` 等待上限 1.5 秒），依次核对系统配置回读、接口运行态与内核 IPv4 默认出口。
3. **临时路由的范围与恢复**：
   - 每次最多管理 1 条 IPv4 主机或 CIDR 路由，必须提供属于所选有线接口直连子网的下一跳；
   - 拒绝 `/0` 默认路由、保留网段、与 VPN（`utun`/`tun`/`tap`/`ppp`/`ipsec`/`gif`/`stf`）或既有路由冲突的目标；
   - 路由账本持久化在 `~/Library/Application Support/local.dylan.ip-switcher/route-v1.json`，使用 `flock` 排他锁串行化操作。添加前原子保存意图，回读吻合后补齐内核身份；撤销时校验设备、MAC、目的、网关、标志位、标记与路由指标全部一致，若已被外部改动或初次缺少完整回读则拒绝自动删除并提示人工核对。
   - 仅路由变更步骤经由 `AuthorizationExecuteWithPrivileges` 调用系统 `/sbin/route`（单条添加或删除）。

---

## 二、四层排障证据链与三类常见误判提醒

现场排障中单看一项工具极易误判。`⌘5 联合取证` 与各模块的联动设计严格遵循「**活不活、哪里坏、开什么、稳不稳**」四层证据链：

1. **活不活 & 稳不稳（ICMP 探测层）**：连续发送 10 次 ICMP Echo（间隔 80 ms），记录响应比、丢包率、`Min / Avg / Max` RTT 与基于 Welford 在线算法计算的总体标准差（抖动 `StdDev`）。
2. **哪里坏（MTR 路径定位层）**：使用 `/usr/sbin/traceroute` 发现逐跳，再并发多轮探测各跳 ICMP 应答，通过 `MTRDiagnostics` 区分中间节点控制面限速与真实端到端劣化。
3. **开什么（端口与服务核验层）**：对目标执行 TCP 端口核验（`nmap -n -sT` 或内置 `TCPConnectFallbackProber`），区分 `open`（监听中）、`closed`（可达未监听，返回 RST）与 `filtered`（被防火墙/ACL 丢弃或回程不可达，无响应）。
4. **综合结论与边界核对层**：结合本机网络上下文（默认出口、主 IPv4 与所有活跃接口）输出四层综合结论，并固定附加以下**三类常见误判提醒**：
   - **误判 1（ICMP 无响应 ≠ 主机断电）**：若目标业务端口返回 `open` 或 `closed`（RST），说明主机在线且三层可达，仅 ICMP Echo 被防火墙或安全组屏蔽；
   - **误判 2（单跳丢包/高延迟 ≠ 端到端故障）**：MTR 中间某跳丢包率 ≥ 10% 或出现单跳延迟尖峰，但后续跳与终点丢包 < 2% 且延迟正常，属典型路由器控制面 ICMP 限速（`rateLimitedIntermediate`），不影响转发平面；
   - **误判 3（`filtered` / `closed` 需结合上下文核实）**：若指定出接口与本机默认出口不同，跨网段目标需核对明细静态路由、对端回程路由、ACL/防火墙策略及服务是否仅监听在 `127.0.0.1`。

> 工具导出报告（Markdown / JSON / RFC 4180 CSV）均自动包含生成时间、本机网络上下文、等效复核 CLI、采集样本数以及固定边界免责声明 `ReportExporter.fixedDisclaimer`。

---

## 三、底层引擎原理与安全边界

### 1. Darwin 免特权 `SOCK_DGRAM` ICMP 探测原理（`Sources/ICMPProber.swift`）

- 在 macOS 上使用 `socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)` 创建无特权 ICMP 套接字，无需 `root` 或 `setuid` 即可收发 Echo 请求/应答；套接字配置 `O_NONBLOCK`、`SO_NOSIGPIPE`、256 KB `SO_RCVBUF`，并在绑定出接口时设置 `IP_BOUND_IF`。
- **内核改写 `identifier` 的适配**：Darwin 内核在 `SOCK_DGRAM` ICMP 会话中会自行重写发出的 ICMP Header `identifier`，因此不能依赖 `identifier` 匹配回包。工作台在 24 字节自定义载荷中写入 `magic (8B) + token (4B) + probeSeq (4B) + sentTimestampNanos (8B)`，由 `ICMPPacketCodec.buildEchoRequest` 构造 RFC 1071 校验和。
- **变长 IPv4 首部解析**：`recvfrom` 收到原始 IPv4 数据报后，`ICMPPacketCodec.parseEchoReply` 从 `bytes[0] & 0x0F` 动态计算 `IHL`（兼容 20 字节标准首部及含 IPv4 Options 的变长首部，如 28 字节），校验 `version == 4`、`ICMP type == 0 && code == 0` 及 `magic` 一致后提取源 IP 与发送时间戳，通过 `(token, probeSeq)` 精确关联高并发多目标探测；错魔数、非 Echo Reply、非 IPv4 或截断报文一律安全返回 `nil`。
- 内置发送令牌限速（默认 100 pps），遇到 `ENOBUFS` / `EAGAIN` 时延迟 15 ms 重试一次；`ICMPProberSession.loopbackSelfTest()` 通过 `127.0.0.1` 免特权收发验证引擎健康状态。

### 2. `mtr` 缺 root 自动切免密双阶段引擎（`Sources/MTREngine.swift`）

- 常见 Homebrew 安装的 `mtr` 在 macOS 上需要 `sudo` / `setuid` 才能打开原始套接字。工作台在每次打开 MTR 视图时先运行免密能力探针（`mtr -n --json -c 1 127.0.0.1`）；若未安装或因缺权限失败，自动锁定为 **原生免密双阶段引擎**：
  1. **阶段 1（路径发现）**：调用系统自带 `/usr/sbin/traceroute -n -q 1 -w 1 -m 30 [-i iface] -- <targetIP>` 解析标准跳、`*` 超时跳与主机名混合跳；
  2. **阶段 2（并发采样）**：复用无特权 `ICMPProberSession` 对全部已发现跳点（及必要时补全的目标终点）并发周期采样，实时更新 `Loss% / Last / Avg / Best / Wrst / StDev` 并执行 `MTRDiagnostics.analyze` 自动归因。

### 3. 无 `nmap` 时的 TCP Connect / ICMP 兜底（`Sources/NmapEngine.swift`）

- **检测到安全白名单内的 `nmap` 时**：运行 `nmap -n -sT -p <ports> [-sV] [-e iface] -oX - -- <targets>`（或 `-sn` 主机发现），通过禁用外部实体解析的 `XMLParser`（`shouldResolveExternalEntities = false`）解析 XML 结果并过滤 `<hosthint>`。
- **未安装 `nmap`（如离线环境或干净 macOS CI）时**：
  - 仅主机发现（`-sn`）自动降级为内置无特权 `ICMPProberSession` Echo 探活；
  - 端口扫描自动降级为 `TCPConnectFallbackProber`：使用非阻塞 `SOCK_STREAM` 套接字 + `DispatchSourceWrite` + `getsockopt(SOL_SOCKET, SO_ERROR)`（最大并发 32，支持 `IP_BOUND_IF` 绑定出接口），连接成功记为 `open (syn-ack)`，`ECONNREFUSED` 记为 `closed (conn-refused)`，超时记为 `filtered (no-response)`。内置兜底不执行协议指纹探测，界面自动禁用 `-sV` 复选框并提示。

### 4. 安全防注入、规模上限与子进程防孤儿回收

- **工具定位白名单（`ToolLocator`）**：仅搜索固定系统与 Homebrew 目录（`/opt/homebrew/bin`、`/opt/homebrew/sbin`、`/usr/local/bin`、`/usr/local/sbin`、`/usr/bin`、`/usr/sbin`、`/sbin`），禁止读取用户 `PATH`，拒绝 `-` 或 `.` 开头及非法字符工具名。
- **参数与输入校验（`TargetValidator`、`CIDRExpander`）**：
  - 拒绝 NUL 字节（`\0`）、空白、引号、分号、管道等危险字符；
  - 拒绝任何以 `-` 开头的目标/网段/接口/端口输入（阻断 `-oN`、`--script=vuln`、`-f`、`-i`、`-p` 等选项注入）；
  - 拒绝 `0.0.0.0` 及无效主机名；
  - CIDR 规模硬限制为最大 `/22`（单网段最多 1,022 个可用主机地址，拒绝 `/21`、`/16`、`/0`），目标列表展开上限 16,384，单次端口展开上限 1,024；
  - Nmap 安全分级：`NmapSafetyAssessment` 直接拒绝 `/21` 及更大网段或非法输入；`/23`、`/22`（> 256 目标）、多目标或 > 32 端口启用 `-sV`、> 100 端口扫描必须用户二次确认；
  - 外部命令一律以 `Process.arguments` 参数数组执行，并以 `--` 终止选项解析，**绝不经由 shell 字符串拼接执行**。
- **异步排空与防孤儿/防僵尸子进程回收（`SafeProcessRunner`、`ProcessRegistry`）**：
  - 使用独立非阻塞 `DispatchSourceRead` 管线排空 `stdout`/`stderr`（单流上限默认 8 MB），避免子进程写满缓冲区死锁；
  - 任务取消或超时后立即发送 `SIGTERM`，若 300 ms 内未退出则升级为 `SIGKILL`，由 `Process.terminationHandler` 与 `ProcessRegistry` 统一登记并彻底回收；应用退出（`applicationWillTerminate`）时调用 `ProcessRegistry.shared.terminateAll()` 清理全部残留子进程。

---

## 四、构建、测试、预览与自检

需要 macOS 13 或更新版本及 Apple Command Line Tools（不依赖任何第三方 Homebrew 运行时）。在 `projects/mac-ip-switcher` 目录执行：

```sh
plutil -lint Info.plist
./test.sh
./build.sh
codesign --verify --deep --strict --verbose=2 "dist/IP 快捷设置.app"
"dist/IP 快捷设置.app/Contents/MacOS/IPSwitcher" --self-check
```

### 高清预览图生成

- **离线无头生成 1.3 + 2.0 全量预览图**（含菜单栏快速入口与 5 个工作台页签）：
  ```sh
  ./test.sh --previews /tmp/mac-net-workbench-previews
  ```
- **已登录桌面原生窗口 + 状态栏实战回归并生成预览图**：
  ```sh
  ./test.sh --native --previews .build/native20
  ```

上述命令在原有 4 张 1.3 截图（`快速入口.png`、`工作台-预览.png`、`工作台-结果.png`、`工作台-最小宽度-深色.png`）基础上，额外使用 `1080×720` 浅色模式及工程样本夹具生成：
- `快速入口-2.0.png`
- `工作台-Tab1-网卡与路由.png`
- `工作台-Tab2-PingTop监控.png`
- `工作台-Tab3-MTR路径.png`
- `工作台-Tab4-Nmap端口.png`
- `工作台-Tab5-联合取证.png`

---

## 五、2.0.0 本机实测验证记录与未验证边界

### 2.0.0（构建 6）本机实测记录

2026-12-07，在 Apple Silicon（`arm64`）/ macOS 27.3（Build `26C5056a`，Apple Swift 6.4.2）独立工作树执行完整离线回归、打包、签名、自检与仓库规范检查：

1. **`plutil -lint Info.plist`**：通过（`Info.plist: OK`，版本 `2.0.0` 构建 `6`，`LSMinimumSystemVersion` `13.0`）。
2. **`./test.sh --previews /tmp/mac-net-workbench-previews`**：全部通过，零编译警告与错误，离线覆盖：
   - 完整保留并跑通 1.3.0 全部回归（内核 IPv4 路由表解析与默认出口比较、无网关静态/DHCP 状态分类、路由边界与冲突/恢复/部分成功/重启核对场景、AppKit 快速入口→预览→授权→返回→恢复/未读/取消/仅授权路径、`SwitchMonitor` 与 `ReadGate` 并发/超时逻辑）。
   - 新增 `Tests/V2ToolchainTests.swift` 全量 2.0.0 离线单测通过：
     - CIDR `/32`、`/31`、`/24`（254 主机）、`/22`（1022 主机）、去重与顺序保留，以及 `/21`、`/16`、`/0`、非法网段与 `-10.0.0.0/24` 拒绝；
     - 目标/接口/端口校验与 `-oN`、`--script=vuln`、`-f`、`-i`、`-p`、`0.0.0.0`、危险字符及端口越界拦截；
     - 20B 标准 IPv4 首部及 28B（含 8B IPv4 Options）变长首部 Echo Reply 解析（内核改写 `identifier` 下按 `magic + (token, probeSeq)` 准确提取源 IP 与时间戳）、畸形/截断报文返回 `nil`、`ICMPProberSession.loopbackSelfTest()`（`127.0.0.1` 免特权收发通过且 RTT > 0）以及 `RollingPingStats` Welford 精度、容量截断与重置；
     - `TracerouteParser` / `MTRJSONParser` 解析与 `MTRDiagnostics.analyze` 自动误判归因（第 2 跳限速 → `.rateLimitedIntermediate`、第 3 跳持续丢包/延迟跃升 → `.pathDegraded`、平稳路径 → `.healthy`、终点不可达 → `.targetUnreachable`）；
     - `NmapXMLParser`（`open`/`closed`/`filtered`/`open|filtered`、`-sV`、`-sn`、`<hosthint>` 去重、损坏 XML 报错）、`NmapSafetyAssessment`（`/23`/`/22`/多目标 `-sV` 需确认，`/21` 拒绝），以及基于本地环回监听/未监听套接字的 `TCPConnectFallbackProber` 实测判定 `open` 与 `closed`；
     - `ReportExporter` 四模块 payload 转 Markdown / JSON Codable 往返 / RFC 4180 CSV（逗号、双引号、换行转义及固定免责声明）；
     - `SafeProcessRunner` 对 `/bin/sleep 30`（及 `exec /bin/sleep 30`）在 ~150 ms 取消与短超时后 2 秒内返回 `.cancelled`/`.timedOut`，`kill(pid, 0) != 0 && errno == ESRCH` 验证子进程完全回收且 `ProcessRegistry.shared.activeCount == 0`。
   - 预览图验收：10 张 PNG 全部生成（`快速入口.png`、`快速入口-2.0.png` 均为 `640×408`；`工作台-预览.png`、`工作台-结果.png` 及 5 个 Tab 预览图均为 `2160×1440`；`工作台-最小宽度-深色.png` 为 `1352×1040`），核验列表、按钮、Swift Charts 多目标曲线与 5 页签排版正常无裁切。
3. **`./build.sh` 与 `codesign --verify --deep --strict --verbose=2 "dist/IP 快捷设置.app"`**：构建并通过本地 ad-hoc 严格签名校验。
4. **`"dist/IP 快捷设置.app/Contents/MacOS/IPSwitcher" --self-check`**：通过；成功只读解析本机内核 IPv4 路由表与 7 个网络服务，默认出口 `Wi-Fi（en0）`，`127.0.0.1` 无特权 ICMP 环回自检通过（RTT < 1 ms）并枚举外部工具状态。
5. **`python3 -B ../../.github/scripts/repo_lint.py`**：仓库布局、工作流过滤与追踪产物检查通过（`repo_lint: OK`）。

### 未验证与现场待验收边界

- **真实物理有线网卡与实网切换写入边界**：本轮验证在无 USB 有线网卡接入的本地开发机上完成，所有 IPv4 写入、系统授权窗口、临时 `/sbin/route` 添加/撤销与重启后路由对账均使用测试替身；实际备用 USB 网卡上的真实授权写盘、DHCP 租约收敛、物理链路路由切换/恢复及跨公网/内网节点实测留待现场专网窗口单独验收。
- **GitHub 托管 CI（`macos-15` 无 Homebrew 离线环境）**：已核对 `.github/workflows/mac-ip-switcher.yml` 与全套测试的离线兼容性，待推送提交并触发远程 CI 后以实际 runner 日志为准。

## 历史版本的验证记录

- 2026-12-04（1.3.0 构建 5）：Apple Silicon / macOS 27.3 完成原生状态栏→弹出框→可缩放工作台与授权回焦测试、内存写入器回读、路由冲突/部分成功/外部改动/撤销回归。
- 2026-12-04（1.2.0）：AppKit 菜单动作、后台设备枚举、可复制摘要与 7 个网络服务只读对照通过。
- 2026-11-18（1.1.1）：新增可空网关、恢复入口与「复制当前参数」，并在千兆 USB 网卡实测 DHCP 切换与静态恢复。
- 2026-11-12（1.0）：初版构建、签名与只读自检通过。
