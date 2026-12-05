# Visio 原生快速绘图

在 Mac 上通过 Parallels 的 `prlctl` 调用 Windows 桌面版 Visio。Codex 可以在 VSDX 工作副本中增页、按名称修改已有图形、导出指定页的 PNG 和 SVG，并在 Mac 上核对保留页。

## 安装与使用

Mac 需要 Python 3。绘图和原生导出还需要 Parallels Desktop、已登录的 Windows 用户、已安装并可打开图纸的桌面版 Visio，以及两端可访问的工作目录。读取页名和比对保留页只用 Python 标准库。

首次安装或后续升级时，可直接运行同步脚本（会自动备份旧安装、清理残留 `obj/` / `__pycache__/`、建立 `~/.agents/skills/visio-native` 软链并核对 SHA-256 与本地单元测试）：

```bash
python3 -B scripts/sync_skill.py --run-tests
python3 -B scripts/sync_skill.py --check
```

若需手动安装，也可将本项目目录复制为 `~/.codex/skills/visio-native` 并软链至 `~/.agents/skills/visio-native`。打开新会话，在有工作图的目录中提出任务，例如：

> 用 $visio-native 打开拓扑图的工作副本，给指定页导出预览。沿线核对两端端口，看不清的字段标为“待确认”。

也可以在本项目目录直接查看磁盘文件或探测已启动的虚拟机：

```bash
python3 scripts/visio.py inspect "$DRAWING"
python3 scripts/visio.py probe --vm "$VM_NAME"
```

`DRAWING` 是 Mac 上的 VSDX 路径，`VM_NAME` 是 Parallels 中的虚拟机名称。调用 Windows 端导出时传入共享目录在 Windows 中的路径。若采用自定义映射，使用 `--guest-helper` 指向与本机同版本的 `render-copy.ps1`。完整示例见 [Skill 操作说明](SKILL.md)。

### 配套效率工具（独立于核心 COM 脚本）

- **大图局部切片**（`scripts/slice_png.py`）：按 VSDX 设备坐标或重叠网格自动把超大原页 PNG 切成高清局部图。
- **可选布局积木**（`scripts/layout-extras.ps1`）：在加载 `native.ps1` 后提供线缆/流量图例（`Put-CableLegend` / `Put-FlowLegend`）、紧凑地址表（`Put-Table`）、堆叠容器（`Put-StackBox`）与正交连线（`Put-OrthoLink`）。
- **只读诊断助手**（`scripts/diagnose.py`）：`probe-retry` 在 VM 挂起/关机时直接退出而不唤醒，仅对 `PrlJob_GetResult: Invalid argument` 自动退避重试；`verify-diff` 识别 `<pp IX='0'/>` 规范化差异与真实图形变更。

## 可选 IP 桥接

默认绘图与旧图核对走 `prlctl` + Windows Visio COM。仅当明确需要使用微软 `Microsoft.Visio.Mcp` 或跨机 IP/TLS 桥接时，使用 `bridge/build-peer.ps1`（防 `obj/` 污染构建）、`bridge/start_session.py`（Mac 一键拉起会话）或 `bridge/mac_relay.py` + `bridge/connect.cmd`（参数详见各自 `--help` / 脚本头注释）。

## 旧图读取与验收

读已保存的旧图使用 `render --saved-copy`。Windows 在独立 Visio 进程中打开只读副本，监督导出并按启动时取得的句柄回收进程。需要查看用户当前未保存的编辑时，使用普通 `render`。端口核对以原页和局部预览为据，只读清一端就记录这一端。业务方向需要图例、箭头或文字佐证。

2026-12-05 在 Mac、Parallels 和 Windows 桌面 Visio 上完成独立公开包的实机全链路验收：包括 COM 增页、`verify` 保留页逐字节核对、`render --saved-copy`（正常导出、1 秒读取超时、错误页名，原件 SHA-256 一致且零新增残留进程或临时目录），以及可选 IP/TLS 桥接在 Windows 11 ARM64 的 `VisioPeer.csproj` 编译、非预期来源连接丢弃、TLS 握手与 MCP `initialize` / `tools/list` 发现。现场图纸和预览由原项目保管。版本变更与验收历史见 [维护记录](CHANGELOG.md)。

在本地运行以下自动化检查可覆盖核心脚本 SHA-256 与契约回归（`test_contracts.py`，含 Visio 2012 连线与公式兜底回归）、读取路径选择（`test_visio_read.py`）、本地 VSDX 检查与核验（`test_visio_local.py`）、IP 桥接鉴权与脱敏检查（`test_bridge.py`）以及配套工具单测（`test_tooling.py`）。测试替换了虚拟机与网络调用，可在未安装 Visio 的环境运行。

```bash
python3 -B -m unittest discover -s tests -v
```

当本机 `Windows 11` 虚拟机处于运行状态时，也可手动运行端到端实机冒烟自检（默认跳过唤醒挂起/关机状态的 VM）：

```bash
python3 -B tests/live_smoke.py --vm "$VM_NAME"
```
