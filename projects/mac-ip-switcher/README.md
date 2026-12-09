# IP 快捷设置（网络工作台）

**2.3.0（构建 11）** 是面向现场网络运维的 macOS 菜单栏应用，提供有线和 Wi-Fi 的 IPv4 配置、临时路由与连通性诊断。

2.3.0 调整了宽窗口下的网络配置表单，在 Wi-Fi 编辑区标明设置的作用范围，并支持保存和复用批量 Ping 常用目标组。

有线链路断开时，菜单栏仍可查看和复制已配置的静态 IPv4。当前配置按网卡、地址、掩码与网关匹配预设，运行地址单独显示。

Wi-Fi 支持静态 IPv4、DHCP 及预览恢复，只改所选网络位置的 Wi-Fi 服务，不按 SSID 保存。可能中断当前联网；应用会在请求系统授权之前另做一次确认。临时路由仍只支持有线维护接口，有线默认出口保护不变。

## 外观主题

从工作台右上角「主题」或菜单栏齿轮 →「外观主题」切换。默认保留现有暖纸风，另可选「液态玻璃」和「Prism 棱镜」。选择在本地记住，不改变网络配置、预设、诊断输入或任务。主题跟随系统浅色/深色；在支持的 SDK 与 macOS 26+ 上，导航、主题入口和主要操作使用 SwiftUI / AppKit 原生玻璃控件，标题栏和表格不透出桌面；旧系统使用 AppKit 磨砂，开启减少透明度时用实底。棱镜主题仅借鉴 [Obsidian Prism](https://github.com/RMvdesi/obsidian-prism) 的光学风格，没有嵌入它的代码或素材。

## 能力总览与菜单栏入口

点击菜单栏的网络图标或按 `⌃⌥⌘I`，查看默认出口、有 IPv4 的隧道接口和有线网卡地址。点击地址可复制；有线网卡被选中时，仍单独显示在线 Wi-Fi 的 IPv4。点击弹出框外或切换应用会收起。批量 Ping 有目标时出现状态计数，点击异常数量会打开异常列表。其他诊断在运行时显示进度，点击可回到对应页面。下方可选择最近两个预设、粘贴目标或打开「网络配置」。齿轮菜单可将全局快捷键改为 `⌃⌥⌘J`、`⌃⌥⌘K`，也可关闭快捷键。

「网络工作台」默认大小为 `1080×720`，最小为 `676×520`。点击顶部页签或使用相应快捷键切换。

| 快捷键 | 页签 | 用法 |
| --- | --- | --- |
| `⌘1` | **网络配置** | 选有线或 Wi-Fi，设置静态 IPv4 或 DHCP；有线可另加临时路由，预览后确认 |
| `⌘2` | **批量 Ping** | 导入目标后点「开始监控」，在列表和曲线中查看丢包、延迟与趋势 |
| `⌘3` | **路径追踪** | 输入单个 IPv4 或域名，选默认 100 轮、自定义 1～1000 轮或持续追踪。可在「参数」启用 PTR 反查 |
| `⌘4` | **端口检测** | 输入目标，选模板或自定义端口后点「开始检测」。模板包括运维常用 `22,443,10050`、网络设备、Web 常用和仅主机发现 |
| `⌘5` | **综合诊断** | 输入单个 IPv4 或域名及关键端口，手动开始采集目标 ICMP、路径与端口状态 |

---

## 一、`⌘1` 网络配置（继承 1.3.0 现场能力）

左侧可选择有线网卡或 Wi-Fi、打开预设或查看历史与恢复选项。宽窗中的配置表单靠近网卡列表，「预览方案」在表单下方。静态 IPv4 可留空网关，选择 DHCP 后隐藏手动 IPv4 字段，有线接口仍可填写临时路由。点「预览方案」查看原配置、目标配置和临时路由，可在预览时调整或取消。点「确认并授权」后，通过操作时间线查看回读结果。

1. **有线 IPv4 配置与预设**：仅通过 System Configuration 对选中的有线 Ethernet 服务写入配置，支持无网关静态 IPv4、DHCP、按服务与网络位置保存的预设及历史恢复点（`previousIPv4Configurations`）。
2. **默认出口保护与运行态观察**：若选定网卡正在承载内核 IPv4 默认出口或默认出口未知，阻止对该网卡的 IPv4 改写。授权后观察窗口约 12 秒（单项系统读取 `ReadGate` 等待上限 1.5 秒），依次核对系统配置回读、接口运行态与内核 IPv4 默认出口。
3. **临时路由的范围与恢复**：
   - 每次最多管理 1 条 IPv4 主机或 CIDR 路由，必须提供属于所选有线接口直连子网的下一跳；
   - 拒绝 `/0` 默认路由、保留网段、与 VPN（`utun`/`tun`/`tap`/`ppp`/`ipsec`/`gif`/`stf`）或既有路由冲突的目标；
   - 路由账本持久化在 `~/Library/Application Support/local.dylan.ip-switcher/route-v1.json`，使用 `flock` 排他锁串行化操作。添加前原子保存意图，回读吻合后补齐内核身份；撤销时校验设备、MAC、目的、网关、标志位、标记与路由指标全部一致，若已被外部改动或初次缺少完整回读则拒绝自动删除并提示人工核对。
   - 仅路由变更步骤经由 `AuthorizationExecuteWithPrivileges` 调用系统 `/sbin/route`（单条添加或删除）。

---

## 二、诊断操作与报告

网络配置页的「发送到…」可将目的、网关或下一跳带入诊断页。也可从批量 Ping 的目标行、路径追踪有地址的跳点或诊断页的「发送到」继续核验。发送会带上来源的出接口设置，在接收页手动开始。批量 Ping 已有目标时，只接收出接口选择相同的跨页目标。其他运行中的任务会提示结束后再试。

### 批量 Ping

宽窗中点击目标可在右侧查看设备采样或手动发送到其他诊断页；窄窗可用行菜单查看采样详情。多目标延迟对照仍可在底部展开。

打开「常用目标组」，输入组名并点「保存当前列表」，即可按导入顺序保存全部目标。下次点「载入并追加」，应用会跳过重复目标并保留列表中已有的统计。监控进行中先点「暂停全部」再载入，准备好后可继续监控。目标组保存在本机，包含目标地址与域名。组右侧的「…」可重命名或删除。当前监控列表最多容纳 16,384 个目标，空间不足时会显示未加入的条目。

1. **粘贴 Excel 多行多列**时，复制含目标的单元格。在批量 Ping 页无文本焦点时按 `⌘V`，或点「粘贴并加入」，有效的新目标会直接加入列表。菜单栏快速入口的「粘贴到批量 Ping」也会打开该页并导入。焦点在目标编辑区时，先用 `⌘V` 粘贴文本，再点「添加到列表」。焦点在搜索框时，`⌘V` 正常粘贴搜索文本。监控中追加的目标沿用当前出接口，加入后会参与后续轮次。
2. **导入目标**时，可用制表符、换行、空格、逗号或分号分隔 IPv4、主机名和 CIDR（最大 `/22`）。列表上限为 16,384 个目标，导入时自动去重，可点「未导入 … 项」查看原因。「导入文件…」读取 UTF-8 文本清单（如 `hosts.txt`）。在「发现在线主机…」中填写网段并点「开始发现」，将有应答的地址加入列表（`fping` 不可用时用内置 ICMP）。空闲时导入只加入列表，点「开始监控」才启动持续采样。
3. **筛选与排序**时，可搜索目标、解析 IP 或状态。列表默认按导入顺序显示，可点击列标题排序，再点切换升降序，也可用「排序」菜单。导出沿用当前筛选和排序。
4. 勾选**「只看异常」**后显示「有丢包」「ICMP 无响应」「解析失败」，未测和已暂停分别计数。已探测但尚无应答，或最近 3 次采样均超时，标为「ICMP 无响应」。其余有应答的目标在累计丢包率 ≥ 10%、最近最多 10 个样本丢包率 ≥ 20% 或最近一次超时时标为「有丢包」。
5. **对照延迟**时，勾选目标行的「图」列，点击图例可单独查看对应曲线。`×` 标记超时，也可通过行菜单查看「采样详情」。

### 综合诊断与报告

点「开始诊断」后，综合诊断依次执行目标 ICMP、逐跳采样、TCP 端口核验，再生成综合结论。目标 ICMP 尝试 10 次，两次探测间等待 80 ms，记录丢包率、RTT 和抖动（`StdDev`）。路径通过 `traceroute` 发现，对有地址的跳点做 5 轮 ICMP 采样。端口核验使用 `nmap` 或内置 TCP Connect。

- 采集快照生成后，可**导出已取得的数据**。报告区分无有效样本与已发送但无应答，缺失指标显示 `—` 或缺样提示。路径中的 `*` 表示跳点地址未知，逐跳样本数仅计入有地址跳点的已发送探测。逐跳证据不足时，故障位置待核对。无端口记录时提示「未采集到目标端口状态」，缺少记录的端口状态为未知。
- 在「探测设置」或「参数」选择**出接口**，默认「系统自动选路」按目标地址查路由。手动选择的接口消失时，页面保留该选择并提示重新选取。路径追踪和综合诊断的报告记录采集时的接口设置，本机默认出口快照在采集时读取。目标实际出接口和回程路径未采集。原生引擎的 `traceroute` 复核命令仅覆盖逐跳发现。
- 批量 Ping 用「导出」，其他诊断页用「导出与复核」。**Markdown 和 JSON** 带时间、网络上下文、样本数、结论、边界说明及可用的复核命令，**CSV**（RFC 4180）保存结果表头和数据行。ICMP 无应答可与目标 TCP 结果交叉核对，单跳应答异常需查看后续跳点。端口状态需结合扫描原因、监听情况、ACL/防火墙与回程路由核实。

---

## 三、底层引擎原理与安全边界

### 1. Darwin 免特权 `SOCK_DGRAM` ICMP 探测原理（`Sources/ICMPProber.swift`）

- 在 macOS 上使用 `socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)` 创建无特权 ICMP 套接字，无需 `root` 或 `setuid` 即可收发 Echo 请求/应答；套接字配置 `O_NONBLOCK`、`SO_NOSIGPIPE`、256 KB `SO_RCVBUF`，并在绑定出接口时设置 `IP_BOUND_IF`。
- **内核改写 `identifier` 的适配**：Darwin 内核在 `SOCK_DGRAM` ICMP 会话中会自行重写发出的 ICMP Header `identifier`，因此不能依赖 `identifier` 匹配回包。工作台在 24 字节自定义载荷中写入 `magic (8B) + token (4B) + probeSeq (4B) + sentTimestampNanos (8B)`，由 `ICMPPacketCodec.buildEchoRequest` 构造 RFC 1071 校验和。
- **变长 IPv4 首部解析**：`recvfrom` 收到原始 IPv4 数据报后，`ICMPPacketCodec.parseEchoReply` 从 `bytes[0] & 0x0F` 动态计算 `IHL`（兼容 20 字节标准首部及含 IPv4 Options 的变长首部，如 28 字节），校验 `version == 4`、`ICMP type == 0 && code == 0` 及 `magic` 一致后提取源 IP 与发送时间戳，通过 `(token, probeSeq)` 精确关联高并发多目标探测；错魔数、非 Echo Reply、非 IPv4 或截断报文一律安全返回 `nil`。
- 内置发送令牌限速（默认 100 pps），遇到 `ENOBUFS` / `EAGAIN` 时延迟 15 ms 重试一次；`ICMPProberSession.loopbackSelfTest()` 通过 `127.0.0.1` 免特权收发验证引擎健康状态。

### 2. 路径追踪的免密引擎与 `mtr`（`Sources/MTREngine.swift`）

使用 Clash Verge 时，保留「系统自动选路」。输入域名后点击「核对 Clash 分流」，应用会对该域名的 443 端口做 TLS 握手，通过本机控制套接字只读核对该连接命中的规则、策略组和节点。代理链与 IP 跳点分别显示。手动指定物理网卡可能使逐跳探测绕过隧道。

- 常见 Homebrew 安装的 `mtr` 在 macOS 上需要 `sudo` / `setuid` 才能打开原始套接字。路径追踪默认使用**原生免密双阶段引擎**，免密能力探针（`mtr -n --json -c 1 127.0.0.1`）通过后，可在「参数」中选用 `mtr --json`。
  1. **路径发现**自动选路优先使用 `/usr/sbin/traceroute -I -n -q 1 -w 1 -m 30 -- <targetIP>`。手选接口时，原生引擎通过 `IP_BOUND_IF` 绑定 ICMP 套接字逐跳探测。每跳显示 IP、地址类型、发现时延和可选的 PTR 主机名。共享地址段 `100.64.0.0/10` 单独标注。星号表示该跳未返回可识别的响应。代理隧道可能隐藏中间跳，选择物理接口可检查直连路径。
  2. **并发采样**复用无特权 `ICMPProberSession` 对有地址的跳点周期采样，更新 `Loss% / Last / Avg / Best / Wrst / StDev`。`MTRDiagnostics.analyze` 根据已取得的样本提示应答异常或证据不足。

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

- **离线生成菜单栏快速入口、工作台及批量 Ping 列表预览**
  ```sh
  ./test.sh --previews /tmp/mac-net-workbench-previews
  ```
- **在已登录的桌面执行原生窗口与状态栏回归并生成预览图**
  ```sh
  ./test.sh --native --previews .build/native20
  ```

常规预览保留 `快速入口.png`、`工作台-预览.png`、`工作台-结果.png`、`工作台-最小宽度-深色.png`。新版快速入口和五个页签继续使用以下兼容文件名，页签以 `1080×720` 浅色窗口和样本数据生成。

- `快速入口-2.0.png`
- `工作台-Tab1-网卡与路由.png`
- `工作台-Tab2-PingTop监控.png`
- `工作台-Tab3-MTR路径.png`
- `工作台-Tab4-Nmap端口.png`
- `工作台-Tab5-联合取证.png`

另有两张批量 Ping 的 64 目标静态导入预览，使用 `676×520` 深色窄窗与 `1280×760` 浅色宽窗。

- `工作台-PingTop-64目标-窄屏深色.png`
- `工作台-PingTop-64目标-宽屏浅色.png`

给 `./test.sh` 加上 `--pingtop-previews <目录>` 可另存批量 Ping 的空白页、64 行列表及窄窗滚动布局预览。

---

## 五、历史版本验证记录与未验证边界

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

### 2.2.0（构建 9）验证边界

- 本机使用 macOS 27.3 / Swift 6.4.2 进行构建、自检和回归；最小窗口的导航布局纳入三主题浅色／深色回归。自动渲染和 CI 不等同于桌面合成效果验收。
- **尚未在真实物理 Wi-Fi 网卡上执行落盘写入**。Wi-Fi 的写入、恢复与授权前取消由测试替身覆盖；真实切换留待有备用连接的维护窗口。
- **液态玻璃的实际折射效果仍待 macOS 26+ 真机桌面专项目测**；离屏预览不含桌面合成，不能据此声称折射、系统减少透明度或旧系统显示效果已经在真实桌面逐项验收。

### 未验证与现场待验收边界

- **真实物理有线网卡与实网切换写入边界**：本轮验证在无 USB 有线网卡接入的本地开发机上完成，所有 IPv4 写入、系统授权窗口、临时 `/sbin/route` 添加/撤销与重启后路由对账均使用测试替身；实际备用 USB 网卡上的真实授权写盘、DHCP 租约收敛、物理链路路由切换/恢复及跨公网/内网节点实测留待现场专网窗口单独验收。
- **GitHub 托管 CI（`macos-15` 无 Homebrew 离线环境）**：已核对 `.github/workflows/mac-ip-switcher.yml` 与全套测试的离线兼容性，待推送提交并触发远程 CI 后以实际 runner 日志为准。

## 历史版本的验证记录

- 2026-12-04（1.3.0 构建 5）：Apple Silicon / macOS 27.3 完成原生状态栏→弹出框→可缩放工作台与授权回焦测试、内存写入器回读、路由冲突/部分成功/外部改动/撤销回归。
- 2026-12-04（1.2.0）：AppKit 菜单动作、后台设备枚举、可复制摘要与 7 个网络服务只读对照通过。
- 2026-11-18（1.1.1）：新增可空网关、恢复入口与「复制当前参数」，并在千兆 USB 网卡实测 DHCP 切换与静态恢复。
- 2026-11-12（1.0）：初版构建、签名与只读自检通过。
