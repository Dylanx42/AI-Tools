# IP 快捷设置（Windows 网络工作台）

基于 [`Dylanx42/AI-Tools` 中的 `projects/mac-ip-switcher`](https://github.com/Dylanx42/AI-Tools/tree/main/projects/mac-ip-switcher)（2.5.0-beta.1）完整适配移植的 **Windows 10/11 原生网络工作台**。

采用 **C# (.NET 8) + Win32 原生网络引擎 + 内嵌 Edge WebView2（严格离线虚拟域）** 架构，1:1 保留原版「暖纸浅色 / 暖纸深色 / 跟随系统」极简设计与 6 款可切换图标，并将所有底层能力映射至 Windows 原生免特权/按需提权 API。

## 核心功能与快捷键

启动后默认进入「批量 Ping」（支持 `WinNetworkWorkbench.exe --ping-group "组名"` 载入常用目标组）；关闭窗口时最小化至系统托盘，按 `Ctrl+Q` 或托盘右键「退出」彻底关闭并回收全部子进程。

| 快捷键 | 页签 / 入口 | 核心能力 |
| :--- | :--- | :--- |
| `Ctrl+1` | **网络配置** | 有线 / USB / Wi-Fi 静态 IPv4（支持空网关）与 DHCP 切换、网卡本机别名、预设与回滚快照、默认出口保护、有线单条受管临时路由（安全校验 + `route-v1.json` 账本指纹核对）、12 秒写后运行态观察、按需 UAC 提权 |
| `Ctrl+2` | **批量 Ping** | 基于 Windows `IcmpSendEcho2Ex` 的**免管理员权限**高并发 ICMP 探测（支持绑定出接口、最高 16,384 目标、`/22` CIDR、Excel `Ctrl+V` 粘贴）、`标记起点` 区间零丢包核对、5 档筛选、常用目标组、`/24` 网段聚合、3 种 Canvas 图表（实时趋势 / 网段与分布 / 逐台基线）、核对清单比对、交接单 TSV 与 MD/JSON/CSV 导出 |
| `Ctrl+3` | **路径追踪** | 免管理员双阶段原生引擎（`IcmpSendEcho2Ex` `TTL=1..30` 支持绑定出接口 + 并发跳点采样）、自动误判归因（正常 / 中间跳限速 / 路径劣化 / 终点不可达 / 盲区）、PTR 反查、Clash Verge / Mihomo 域名分流核对（`\\.\pipe\verge-mihomo` 及本机控制器） |
| `Ctrl+4` | **端口检测** | 4 套运维预设 + 自定义端口、安全上限与二次确认、白名单 `nmap.exe` XML 解析（禁用 DTD/XXE），未安装 Nmap 时自动降级为内置异步 TCP Connect（可绑定源 IP）与 ICMP 探活 |
| `Ctrl+5` | **综合诊断** | 4 步串联（10 次 ICMP → 路径 5 轮采样 → 端口核验 → 4 层综合结论）、连续 3 跳及以上无回应折叠、误判核对提示与报告导出 |
| `Ctrl+Alt+I` / `Ctrl+Shift+I` | **托盘速览** | 系统托盘左键或全局热键弹出 376px 极简速览浮窗：默认出口、隧道与无线/有线 IPv4 一键复制、批量 Ping 实时状态跳转、最近预设与快速粘贴 |

## macOS → Windows 底层适配对照

- **免管理员 ICMP 与逐跳发现**：用 `iphlpapi.dll` 的 `IcmpSendEcho2Ex` 替代 Darwin `SOCK_DGRAM` ICMP + `IP_BOUND_IF`，天然免管理员权限且原生支持 `SourceAddress` 绑定出接口与 `TTL=1..30` 逐跳发现。
- **网卡配置与离线静态回读**：用 `NetworkInterface` + `GetAdaptersInfo` 读取运行态与 DHCP 租约，同时只读解析 `HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\{GUID}`，因此**有线链路断开时仍能准确读取已配置的静态 IPv4**。
- **按需 UAC 提权**：主工作台平时以普通用户运行；仅在提交网卡 IP/路由变更或「仅验证系统授权」时，以 `Verb = "runas"` 拉起 `--elevated-apply` 提权子任务执行 `netsh` 与 `CreateIpForwardEntry2` / `DeleteIpForwardEntry2` 并做回读核对。
- **持久化目录**：配置、预设、历史与路由账本保存在 `%LocalAppData%\WinIPSwitcher\`。
- **子进程防孤儿**：通过 Windows **Job Object**（`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`）与无 Shell `ArgumentList` 调用，确保异常退出或取消时子进程彻底回收。

## WinUI 3 预览

原生 WinUI 3 版本位于 `src/WinNetworkWorkbench.WinUI`，使用 .NET 10 和 Windows App SDK。它与 WinForms 版共享网络核心，可查看网卡和默认出口，管理本地预设，运行批量 Ping、路径追踪和本机诊断，以及查看本机端口。网络配置只读。标题栏与内容区支持浅色、深色和跟随系统。

「本机端口」仅列出本机 TCP 监听和 UDP 绑定端点。「综合诊断」仅执行本机自检。预览版不提供远端端口检测、目标联合诊断或网卡写入。下文的默认 build.ps1 构建具有网卡写入能力的 WinForms 版，请单独分发。

批量 Ping 每页 25 项，趋势图展示当前页首个有采样的目标，导出覆盖当前筛选的全部页面。部分导入失败时保留原输入，修正后可重新导入，重复目标会跳过。

使用 .NET 10 SDK 在项目目录构建 Windows x64 自包含版本。首次还原依赖需要访问 NuGet。

```powershell
pwsh -File .\build-winui.ps1
```

双击 `dist\WinUI-只读预览-win-x64\WinNetworkWorkbench.WinUI.exe`。只需分发这个单文件，首次启动会自动解压运行库。预设和主题保存在 `%LOCALAPPDATA%\WinIPSwitcher.WinUI`。

窗口示例与详细操作见 [WinUI 3 文档提案 #61](https://github.com/Dylanx42/AI-Tools/pull/61)。

## 运行、测试与打包

需要 Windows 10/11、Edge WebView2 Runtime（Win11 自带）与 .NET 8 SDK：

```powershell
# 运行全部离线单元测试 + 应用构建 + 本机只读自检
pwsh -File .\test.ps1

# 发布自包含便携版到 dist\WinNetworkWorkbench\（目标机器无需安装 .NET 8 运行时）
pwsh -File .\build.ps1

# 发布为更轻量的框架依赖版（需已安装 .NET 8 Desktop Runtime）
pwsh -File .\build.ps1 -FrameworkDependent

# 仅执行命令行只读自检
.\dist\WinNetworkWorkbench\WinNetworkWorkbench.exe --self-check

# 启动并直接载入指定常用目标组
.\dist\WinNetworkWorkbench\WinNetworkWorkbench.exe --ping-group "核心链路"
```

## 安全与未验证边界说明

- 默认出口保护会在修改有线默认出口或默认出口未知时阻止写入；修改 Wi-Fi 配置前会进行二次确认。
- 本仓库离线测试覆盖全部核心算法、验证防注入、路由账本状态机、`127.0.0.1` 无特权 ICMP 环回、环回端口探测及只读网卡/路由表解析；**真实物理网卡 UAC 写盘切换与路由变更**建议在有备用维护连接的窗口进行现场实测验收。
