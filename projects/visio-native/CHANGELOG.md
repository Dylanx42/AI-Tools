# 维护记录

本页仅记录公开版 `projects/visio-native/` 的脱敏变更与验收状态；客户图纸、现场截图和项目专用配置留在本地工作环境。

## 2026-12-05 — IP 桥接迁入、单测扩展与双端接手基线

- **变更内容**：
  - 从本地集成源只读复制并脱敏迁入可选 IP/TLS 桥接模块 [`bridge/`](bridge/README.md)（`mac_relay.py`、`connect.cmd`、`VisioPeer.cs`、`VisioPeer.csproj`、`bridge/README.md`），仅在明确要求微软 `Microsoft.Visio.Mcp` 或跨机 IP 桥接时启用，默认工作流仍为 Parallels `prlctl` + Windows Visio COM。
  - 在 `bridge/mac_relay.py` 合入来源 IP 过滤加固（非预期来源连接仅关闭丢弃，不中止监听中继）与跨平台原子票据发布；在 `bridge/connect.cmd` 改用通用的 `VISIO_BRIDGE_BASE`（默认 `%LOCALAPPDATA%\VisioBridge`）。
  - 保持 4 个实机验收过的核心脚本（`scripts/visio.py`、`native.ps1`、`render-copy.ps1`、`demo.ps1`）与 `5c876be` 逐字节一致。
  - 新增跨平台单元测试 [`tests/test_visio_local.py`](tests/test_visio_local.py)（本地 VSDX `inspect`/`verify`）与 [`tests/test_bridge.py`](tests/test_bridge.py)（私有 IPv4 校验、非预期来源丢弃、凭证鉴权与防泄漏扫描）；扩展 Windows CI 自动校验 `py_compile`、`unittest`、PowerShell AST 与 `.NET 10` `VisioPeer.csproj` 构建。
  - 更新根 [`AGENTS.md`](../../AGENTS.md)、[`README.md`](README.md) 与 [`SKILL.md`](SKILL.md)，确立 `AI-Tools` 为公开版唯一事实来源及 Codex / Antigravity 双端共用规范。
- **验证状态**：
  - 自动化验证：Mac 与 GitHub Actions `windows-latest` CI 覆盖 Python 语法检查、全部无 VM 单元测试、PowerShell 语法解析与 `VisioPeer.csproj` 编译。
  - 历史实机验证参考（未在本次纯代码/文档变更中重跑）：2026-12-04 在 Mac + Windows 11 ARM64（`.NET 10.0.404` + `Microsoft.Visio.Mcp 1.0.0-preview.60663490`）上以合成测试图完成 IP/TLS 桥接全链路实机验收；2026-12-05 在 Mac + Parallels + Windows 桌面 Visio 上完成 COM 核心脚本验收。

## 2026-12-05 — 公开版首次发布（PR #40 / `5c876be`）

- 发布可独立安装的 `projects/visio-native/`，默认从 Mac 通过 `prlctl` 调用 Windows Visio COM，支持工作副本增页、按 `NameU` 局部修订、原生 PNG/SVG 导出、复杂旧图 `render --saved-copy` 只读读取及 `verify` 保留页核对。
- 实机与自动化验证：2026-12-05 完成正常导出、1 秒读取超时（进程句柄精准回收）、错误页名三项桌面 Visio 验收（原件 SHA-256 一致，残留进程与临时目录为零）；Mac 两项读取路径测试及 Windows CI（`47392398738`）全部通过。
