# 维护记录

本页仅记录公开版 `projects/visio-native/` 的脱敏变更与验收状态；客户图纸、现场截图和项目专用配置留在本地工作环境。

## 2026-12-06 — 高危/冗余脚本清理、`sync_skill` 路径加固与完整业务习惯恢复

- **变更内容**：
  - **删除高危与低频冗余脚本**：移除 `scripts/diagnose.py`、`scripts/layout-extras.ps1`、`bridge/start_session.py` 与 `tests/live_smoke.py`，并同步精简 `.github/workflows/visio-native.yml` 的 `py_compile` 目标列表。只读复核 `bridge/build-peer.ps1` 与 `scripts/render-copy.ps1`，确认两者不存在越界删除或破坏宿主/共享目录风险。
  - **加固 [`scripts/sync_skill.py`](scripts/sync_skill.py)**：将 `IGNORE_DIRS` 严格拆分为 `SKIP_SCAN_DIRS`（扫描跳过）与 `STALE_CACHE_DIRS`（仅允许清理 `__pycache__`、`bin`、`obj`），在遍历与清理中跳过 `.git`、`.venv` 及符号链接；新增 `validate_sync_target` 于 `sync_package` 最开头执行（早于备份目录创建），拒绝符号链接、根目录、`Path.home()`、源码自身及其父子目录、任何含 `.git` 目录的目标以及不含 `name: visio-native` 的非空目录；`find_stale_artifacts` 跳过 `.git`/`.venv` 子树使 `--check` 不对合法 `.venv/` 误报。
  - **迁移 XML 解析辅助**：将 `cell_value`（优先 `V`、回退非占位公式 `F`）与 `is_one_d_connector`（兼容 `BeginX`/`EndX`、`OneD`、`ObjType`）迁移至 [`scripts/slice_png.py`](scripts/slice_png.py)，更新 `_collect_shapes` 与 `load_vsdx_page` 复用 `cell_value` 解析仅有公式 `F` 的页面尺寸与图形坐标；同步更新 [`tests/test_contracts.py`](tests/test_contracts.py) 与 [`tests/test_tooling.py`](tests/test_tooling.py) 覆盖负向路径校验、`.venv` 保留及公式 `F` 裁剪坐标回归。
  - **恢复中文完整业务版 [`SKILL.md`](SKILL.md) 与更新 [`README.md`](README.md)**：对照 `38283bf` 完整恢复最短 6 步工作流、`native.ps1` API 签名、复杂旧图只读取证规范、三类图与线缆/流量层配色表、快速布局与已知故障最短处理要点及脱敏边界，同时彻底清除已删文件的引用。
- **验证与实机边界**：
  - 自动化验证：本地执行 `py_compile`、`python3 -B -m unittest discover -s projects/visio-native/tests -v` 与 `repo_lint.py` 全部通过。
  - 实机验证边界：核心 4 脚本（`scripts/visio.py`、`scripts/native.ps1`、`scripts/render-copy.ps1`、`scripts/demo.ps1`）保持逐字节未改，沿用 2026-12-05 Mac + Parallels + 桌面 Visio 实机全链路验收结果；本轮变更严格在无 VM 环境下完成，未唤醒任何虚拟机。

## 2026-12-06 — 面向代理的文本审校与可执行契约加固

- **变更触发**：依据 3×3 盲法消融实验结论（精简极简组在保留同等级通过率下达到预注册修剪阈值，且 `references/workflow.md` 与 `bridge/README.md` 在 6 次有效运行中均 `0/6` 被打开），以及复现出的 Visio 2012 VSDX XML 解析盲区（真实动态连接线无 `OneD` 属性、`<Cell>` 仅含公式 `F`）。
- **变更内容**：
  - 新增 [`tests/test_contracts.py`](tests/test_contracts.py)：用可执行断言固化 4 个实机签收脚本的 SHA-256 锁定、PowerShell 绘图不变量、二进制与会话票据零提交、Markdown 内部断链校验，以及 Visio 2012 连线与公式兜底回归测试。
  - 在原 `scripts/diagnose.py` 中新增 `cell_value`（支持 `<Cell F="..."/>` 公式兜底并过滤 `No Formula`）与 `is_one_d_connector`（以 `BeginX`/`EndX` 识别 1-D 连接线并兼容旧版属性），同时更新 `_shape_snapshot` 复用 `cell_value`（现已迁移至 [`scripts/slice_png.py`](scripts/slice_png.py)）。
  - 删除未被打开的 `references/workflow.md` 与 `bridge/README.md`，精简 [`SKILL.md`](SKILL.md) 并清理 [`README.md`](README.md) 与历史记录中的无效内链。
- **验证与待办**：
  - 自动化验证：Mac 本地 `py_compile`、`unittest discover -s tests -v`（含新增契约与 XML 回归测试）及仓库全局 `repo_lint.py` 全部通过；Windows CI（`windows-latest`）同步验证 `py_compile`、`unittest`、PowerShell AST 及 `VisioPeer.csproj` 编译。
  - 实机验证边界：核心 4 脚本未经改动，沿用 2026-12-05 桌面 Visio 实机验收记录；XML 辅助函数已在单测覆盖，不涉及 VM 写入。

## 2026-12-06 — 工具箱全套增强（同步、局部切片、布局积木、诊断、桥接引导与实机冒烟）

- **变更内容**：
  - 保持 4 个实机签收过的核心脚本（`scripts/visio.py`、`native.ps1`、`render-copy.ps1`、`demo.ps1`）逐字节不变。
  - 新增 [`scripts/sync_skill.py`](scripts/sync_skill.py)：一键备份旧版、清理残留 `obj/`/`bin/`/`__pycache__/`、同步安装到 `~/.codex/skills/visio-native` 与 `~/.agents/skills/visio-native` 软链，并提供 `--check` SHA-256 一致性校验与 `--run-tests`。
  - 新增 [`scripts/slice_png.py`](scripts/slice_png.py)：基于 VSDX 设备坐标与页面英寸宽高，自动调用 `sips` 裁剪设备局部（`shapes`）或生成重叠网格切片（`grid`）。
  - 新增 `scripts/layout-extras.ps1`（后于本轮清理）：提供可选的线缆/流量图例（`Put-CableLegend` / `Put-FlowLegend`）、紧凑地址表（`Put-Table`）、虚线堆叠容器（`Put-StackBox`）与直角正交连线（`Put-OrthoLink`）。
  - 新增 `scripts/diagnose.py`（后于本轮清理）：`probe-retry` 在 VM 挂起/关机时直接返回不自动唤醒，运行中遇到 `PrlJob_GetResult: Invalid argument` 自动退避重试一次；`verify-diff` 区分 `<pp IX='0'/>` 规范化差异与真实图形改动。
  - 新增 `bridge/build-peer.ps1`（重定向 MSBuild 中间目录至 `%TEMP%`，防止污染共享目录 `bridge/obj/`）与 `bridge/start_session.py`（后于本轮清理）。
  - 新增 `tests/live_smoke.py`（后于本轮清理）及 [`tests/test_tooling.py`](tests/test_tooling.py)（跨平台单元测试）。
  - 升级 `.github/workflows/visio-native.yml` 至 `checkout@v7`、`setup-python@v7`、`setup-dotnet@v6`（消除 Node.js 20 弃用告警），覆盖全部脚本语法解析与 `build-peer.ps1` 无污染编译验证。
- **验证状态**：
  - 自动化验证：Mac 与 GitHub Actions `windows-latest` CI 覆盖全部 Python 语法检查、20 项无 VM 单元测试（原 12 项 + 新增 8 项）、`scripts/*.ps1` 与 `bridge/*.ps1` PowerShell 语法解析及 `build-peer.ps1` 编译（确认无 `bridge/obj` 生成）。
  - 实机验证边界：提交本增强套件时本机 `Windows 11` 虚拟机处于 `suspended` 状态（按规范未自动唤醒）；核心 4 脚本未经改动，沿用 2026-12-05 实机全链路验收结果。

## 2026-12-05 — 独立公开包（`0a37d72`）Mac/Windows 实机全链路复验

- **验证范围**：在 Mac + Parallels Desktop `Windows 11` ARM64 + 桌面版 Visio 环境下，直接使用 `projects/visio-native/` 独立安装包执行实机验证（合成测试图与临时隔离会话，不含客户数据）。
- **COM 路径实测**：
  - `probe` 正常探测运行状态与共享盘映射；`run` 加载 `native.ps1` 完成新建/增页、局部修改、备份与 PNG/SVG 导出。
  - 在已持久化的基准合成图上增页后，`inspect` 与 `verify` 核对保留页 `id_equal`、`xml_equal`、`relationships_equal` 均通过（首次 `Documents.Add` 保存的文本节点在重开再保存时由 Visio 规范化一次，之后稳定保持逐字节一致）。
  - `render --saved-copy` 在独立私有 Visio 进程中完成正常导出、错误页名报错拒绝、以及 1 秒超时回收（退出码 `124`）；测试前后工作图 SHA-256 一致，零新增残留 Visio 进程及 `visio-read-*` 临时目录。
- **IP/TLS 桥接实测**：
  - 在 Windows 11 ARM64 使用 `.NET 10.0.404` Release 编译公开包 `bridge/VisioPeer.csproj` 通过。
  - 在 Mac 与 Windows 11 虚拟机私网间启动 `bridge/mac_relay.py` 与 `bridge/connect.cmd`（经 `VISIO_BRIDGE_BASE` / `VISIO_BRIDGE_PEER` 指向本地安装运行时与临时编译产物）：验证了非预期来源 TCP 连接被直接丢弃而不中止监听或删除票据；正式会话建立 TLS 1.2+ 握手后立即清理一次性票据，并完成 MCP `initialize`（`VisioMCPServer`）与 `tools/list`（8 个工具）发现，会话结束后零残留 `dotnet` / 新增 Visio 进程。

## 2026-12-05 — IP 桥接迁入、单测扩展与双端接手基线（PR #41 / `0a37d72`）

- **变更内容**：
  - 从本地集成源只读复制并脱敏迁入可选 IP/TLS 桥接模块 `bridge/`（`mac_relay.py`、`connect.cmd`、`VisioPeer.cs`、`VisioPeer.csproj`），仅在明确要求微软 `Microsoft.Visio.Mcp` 或跨机 IP 桥接时启用，默认工作流仍为 Parallels `prlctl` + Windows Visio COM。
  - 在 `bridge/mac_relay.py` 合入来源 IP 过滤加固（非预期来源连接仅关闭丢弃，不中止监听中继）与跨平台原子票据发布；在 `bridge/connect.cmd` 改用通用的 `VISIO_BRIDGE_BASE`（默认 `%LOCALAPPDATA%\VisioBridge`）。
  - 保持 4 个实机验收过的核心脚本（`scripts/visio.py`、`native.ps1`、`render-copy.ps1`、`demo.ps1`）与 `5c876be` 逐字节一致。
  - 新增跨平台单元测试 [`tests/test_visio_local.py`](tests/test_visio_local.py)（本地 VSDX `inspect`/`verify`）与 [`tests/test_bridge.py`](tests/test_bridge.py)（私有 IPv4 校验、非预期来源丢弃、凭证鉴权与防泄漏扫描）；扩展 Windows CI 自动校验 `py_compile`、`unittest`、PowerShell AST 与 `.NET 10` `VisioPeer.csproj` 构建。
  - 更新根 [`AGENTS.md`](../../AGENTS.md)、[`README.md`](README.md) 与 [`SKILL.md`](SKILL.md)，确立 `AI-Tools` 为公开版唯一事实来源及 Codex / Antigravity 双端共用规范。
- **验证状态**：
  - 自动化验证：Mac 与 GitHub Actions `windows-latest` CI 覆盖 Python 语法检查、12 项无 VM 单元测试、PowerShell 语法解析与 `VisioPeer.csproj` 编译。
  - 历史实机验证参考：2026-12-04（集成源 IP 桥接合成图验收）与 2026-12-05（COM 核心脚本验收），独立公开包 `0a37d72` 的复验记录见上节。

## 2026-12-05 — 公开版首次发布（PR #40 / `5c876be`）

- 发布可独立安装的 `projects/visio-native/`，默认从 Mac 通过 `prlctl` 调用 Windows Visio COM，支持工作副本增页、按 `NameU` 局部修订、原生 PNG/SVG 导出、复杂旧图 `render --saved-copy` 只读读取及 `verify` 保留页核对。
- 实机与自动化验证：2026-12-05 完成正常导出、1 秒读取超时（进程句柄精准回收）、错误页名三项桌面 Visio 验收（原件 SHA-256 一致，残留进程与临时目录为零）；Mac 两项读取路径测试及 Windows CI（`47392398738`）全部通过。
