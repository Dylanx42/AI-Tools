# Windows 网络工作台 · WinUI 3 预览

原生 Windows 桌面工具，用于查看网卡状态、观察 Ping 延迟和排查网络连接。界面使用 WinUI 3，基于 .NET 10，复用 Windows 移植版的网络诊断逻辑。

本文展示的是独立预览构建 `2.5.0-winui.1`。上游 Windows 移植及其当前状态见 [Windows 移植 PR #59](https://github.com/Dylanx42/AI-Tools/pull/59)。这份说明不提供官方下载。

## 使用说明

### 启动

在 Windows 11 x64 上，将 WinUI 3 便携版完整解压到一个目录，双击 `WinNetworkWorkbench.WinUI.exe`。保留同目录的 DLL 和资源文件。日常使用普通用户权限即可。

### 第一次使用

1. 打开 **网络概览**，选择网卡，查看当前 IPv4、子网掩码、网关、DNS 和默认出口。可新建、编辑或复制本地预设。系统 IP、DNS 和路由在此预览版中只读。
2. 打开 **批量 Ping**，点击 **本机回环** 添加 `127.0.0.1`，然后点击 **开始监控**。确认发送计数和趋势图更新后，点击 **暂停监控**、**恢复监控** 或 **停止**。使用 **导出 CSV** 保存结果，**更多** 菜单也提供 Markdown 和 JSON。
3. 打开 **综合诊断**，点击 **运行本机自检**。程序读取 IPv4 网卡、路由和活动隧道，并测试本机回环。需要保留记录时，点击 **导出诊断摘要**。

| 页面 | 用途 |
| --- | --- |
| 路径追踪 | 输入有权诊断的单个 IPv4 地址或域名，查看各跳的响应并导出结果。 |
| 本机端口 | 查看 Windows 上的 TCP 监听和 UDP 绑定，按地址、端口号或协议筛选。 |
| 设置 | 切换应用主题、收起到托盘或退出。关闭主窗口会退出程序。若希望继续监控，请使用 **收起到托盘**。 |

### 主题和快捷键

在 **设置 → 外观与窗口 → 应用主题** 中，可以选择 **跟随系统**、**浅色** 或 **深色**。应用会记住选择，标题栏、窗口按钮和内容区同步切换。在跟随系统模式下，应用采用 Windows 当前的主题。Windows 高对比度启用时，标题栏采用系统配色。

| 快捷键 | 操作 |
| --- | --- |
| `Ctrl+1` 至 `Ctrl+5` | 依次切换网络概览、批量 Ping、路径追踪、本机端口和综合诊断 |
| `F5` | 刷新当前页的数据，在综合诊断页运行本机自检 |
| `Ctrl+Shift+I` | 在应用窗口内打开速览 |
| `Ctrl+Q` | 退出工作台 |

预设和主题保存在 `%LOCALAPPDATA%\WinIPSwitcher.WinUI`。

## 页面截图

### 批量 Ping

下图使用本机回环地址，展示发送统计、丢包率、延迟趋势和目标列表。数值仅为本次示例。

![WinUI 3 批量 Ping 页面，显示 127.0.0.1、延迟趋势和目标列表](images/batch-ping.jpg)

### 设置与主题

下图展示同一设置页的三种模式。截图中的 Windows 系统主题为浅色。

![WinUI 3 设置页面，标题栏和内容区跟随系统浅色主题](images/titlebar-system.jpg)

![WinUI 3 设置页面，标题栏和内容区使用手动浅色主题](images/titlebar-light.jpg)

![WinUI 3 设置页面，标题栏和内容区使用手动深色主题](images/titlebar-dark.jpg)

## 从 WinUI 3 源码构建

在包含 WinUI 3 预览源码的检出中，使用 .NET 10 SDK，从仓库根目录运行以下命令。

```powershell
dotnet publish .\projects\win-ip-switcher\src\WinNetworkWorkbench.WinUI\WinNetworkWorkbench.WinUI.csproj -c Release -o .\projects\win-ip-switcher\dist\WinNetworkWorkbench.WinUI
```

打开输出目录里的 `WinNetworkWorkbench.WinUI.exe`。如需移动便携版，请一起移动整个输出目录。
