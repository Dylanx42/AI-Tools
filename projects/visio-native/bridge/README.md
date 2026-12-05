# 可选：从 Mac 通过 IP/TLS 桥接 Windows Visio Desktop MCP

默认绘图与改图流程仍使用 Parallels 的 `prlctl` 调用 Windows Visio COM（`scripts/visio.py`）。只有在用户明确要求使用微软官方 `Microsoft.Visio.Mcp` 或跨机 IP 桥接时，才启用本目录提供的可选桥接。

Mac 端将 `bridge/mac_relay.py` 作为本地 stdio MCP 入口，绑定虚拟机私有网段 IPv4 地址；Windows 已登录桌面会话运行 `bridge/connect.cmd`（启动 `VisioPeer.dll`）主动发起出站 TLS 1.2+ 连接，校验临时证书的 SHA-256 指纹与一次性 256 位会话凭证，并在当前交互桌面会话（`SessionId != 0`）中拉起 `VisioMCPServer.dll`。Windows 端无需开放入站端口；非预期来源 IP 的连接会被直接丢弃而不中断中继，会话凭证在握手完成或退出时立即删除。

## 使用方法

1. 确认 Windows 虚拟机已登录、桌面版 Visio 已激活，并已查明宿主机私有网段 IP（`MAC_VM_IP`）、Windows 地址（`WIN_VM_IP`）和双方共享目录映射。
2. 在共享工作目录内准备仅当前用户可读写的会话目录（例如权限 `0700`），并指定尚不存在的凭证文件路径 `SESSION_DIR/connect.json`。
3. **推荐方式（Mac 一键引导）**：直接将 `bridge/start_session.py` 配置为 Mac 端本地 stdio MCP 启动命令，它会自动拉起 `mac_relay.py`、等待一次性凭证生成后通过 `prlctl exec --current-user` 在 Windows 桌面会话启动 `connect.cmd`：

```bash
python3 "$SKILL_DIR/bridge/start_session.py" --vm "$VM_NAME" --bind "$MAC_VM_IP" --peer "$WIN_VM_IP" --ticket "$SESSION_DIR/connect.json" --guest-cmd "$GUEST_CONNECT_CMD" --guest-ticket "$GUEST_TICKET"
```

   也支持分步手动启动：在 Mac 端先运行（默认等待 Windows 120 秒，可通过 `--wait` 调整）：

```bash
python3 "$SKILL_DIR/bridge/mac_relay.py" --bind "$MAC_VM_IP" --peer "$WIN_VM_IP" --ticket "$SESSION_DIR/connect.json"
```

4. 凭证文件生成后，若采用分步方式，在已登录的 Windows 桌面会话运行（或通过 `prlctl exec --current-user` 引导）：

```bat
<SHARED_SKILL_DIR>\bridge\connect.cmd <SHARED_SESSION_DIR>\connect.json
```

5. 通过 MCP 完成页面操作后显式保存并关闭文档；保留页核对仍使用 Mac 本地命令：

```bash
python3 "$SKILL_DIR/scripts/visio.py" verify --before "$BACKUP" --after "$DRAWING" --keep "$UNCHANGED_PAGE"
```

## Windows 端部署与环境变量

在 Windows 上安装并激活 Visio Desktop 与 `.NET 10 SDK`，用 NuGet 安装 `Microsoft.Visio.Mcp`（如 `1.0.0-preview.60663490`），并在 Windows 编译 `VisioPeer.csproj`。推荐使用配套的 `build-peer.ps1`，将 MSBuild 中间目录重定向到 `%TEMP%`，避免在共享目录生成 `bridge/obj/`：

```powershell
.\bridge\build-peer.ps1 -OutputDir C:\VisioBridge\peer
```

`connect.cmd` 默认从 `%LOCALAPPDATA%\VisioBridge`（可通过 `VISIO_BRIDGE_BASE` 覆盖）查找以下组件，也可按需单独覆写：

- `VISIO_BRIDGE_BASE`：基础目录，默认 `%LOCALAPPDATA%\VisioBridge`
- `VISIO_BRIDGE_DOTNET`：`dotnet.exe` 路径
- `VISIO_BRIDGE_PEER`：`VisioPeer.dll` 路径
- `VISIO_BRIDGE_MCP`：正式包内 `VisioMCPServer.dll` 路径

本路径为自建跨机传输适配（微软文档仅描述同机桌面客户端），不登记全局 MCP、开机服务或防火墙例外。详见 [微软运行前提](https://microsoft.github.io/Visio-Desktop-MCP-Server/setup/prerequisites/) 与 [文档与页面工具](https://microsoft.github.io/Visio-Desktop-MCP-Server/tools/manage-document/)。
