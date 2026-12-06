---
name: visio-native
description: 通过 macOS Parallels Desktop 调用 Windows Visio 原生 COM，创建或修改可编辑网络拓扑、在原 VSDX 增页、复用本地图标并导出预览。仅在明确使用 Visio/PD 时启用。
---

# Visio 原生快速绘图

Mac 默认使用 Parallels 调用 Windows Visio COM。优先 **本地读 ZIP → 一次 COM 批量修改 → 原生导出 → 看图修局部**。用已安装桌面版 Visio，不把栅格图包装成 VSDX。GUI 仅用于 COM 无法覆盖的交互或用户要求的桌面验收。

## 最短工作流（6 步）

1. 读项目约定、确认目标页与参考图，备份到用户工作目录。先用 `inspect` 看页名/ID/数量，避免把完整 XML、Masters 或旧会话塞入上下文。
2. `probe` 一次取得运行中 Visio、已打开文档、保存状态和共享盘。`prlctl` 用已观察到的 VM 名及 `--current-user`。不要假定共享盘符。
3. 有参考图时只导出相关页看图；`masters --match ...` 只找需要的图标。复用本地 VSS/VSSX 或参考文档 Master，图标标签仍写实际设备，不继承参考项目数据。
4. 先定**逻辑层级/并行关系**，再定坐标、连线和端口/IP。完整交付按无连线、逻辑、流量分析三类组织，共用一套设备坐标；只要求某一页时只做该页。结构变动才重画指定页；小修改用稳定 `NameU` 定点更新。
5. 在工作目录写一个短 PowerShell 作业，加载 `native.ps1`，一次完成 Drop、连线、标注、Save、Export。同一 VM 的 COM 调用串行，不同时发起多个 `prlctl`；不要每个形状调用一次工具；函数返回只输出 Shape，COM 返回的 `0` 必须吞掉。
6. 看 PNG（必要时局部放大），按受影响部分修正；核对接口地址/掩码、端口配对、去回程和保留页。完成后同步现有台账/交付包，沿用原文件。

## CLI 入口与 `--help`（变量占位，按需查看参数）

下面路径均为变量占位，而非机器固定路径；可通过 `--help` 查看各脚本完整参数。`run` 执行经核对 SHA-256 的本地作业，需先把作业与 `native.ps1` 复制到共享工作目录。

```bash
python3 "$SKILL_DIR/scripts/visio.py" --help
python3 "$SKILL_DIR/scripts/visio.py" inspect "$DRAWING"
python3 "$SKILL_DIR/scripts/visio.py" probe --vm "$VM_NAME"
python3 "$SKILL_DIR/scripts/visio.py" masters --vm "$VM_NAME" --file "$GUEST_STENCIL" --match '交换机|防火墙' --limit 12
python3 "$SKILL_DIR/scripts/visio.py" render --vm "$VM_NAME" --file "$GUEST_REFERENCE" --page "$PAGE_NAME" --out "$GUEST_OUTPUT_DIR"
python3 "$SKILL_DIR/scripts/visio.py" run --vm "$VM_NAME" --script "$LOCAL_JOB" --guest-script "$GUEST_JOB"
python3 "$SKILL_DIR/scripts/visio.py" verify --before "$BACKUP" --after "$DRAWING" --keep "$UNCHANGED_PAGE"

python3 "$SKILL_DIR/scripts/slice_png.py" --help
python3 "$SKILL_DIR/scripts/sync_skill.py" --help
```

- `visio.py` 仅依赖 Python 标准库：`inspect`/`verify` 在 Mac 本地读 VSDX ZIP；其余子命令通过 `prlctl exec <VM> --current-user powershell.exe -NoProfile -EncodedCommand ...` 调用已安装 Visio。
- `run` 在宿主校验本地作业 SHA-256 后，在 Guest 读取共享路径执行，避免长脚本塞入命令行参数；中文脚本使用 UTF-8 BOM（无 BOM 也以显式 UTF-8 读取），不修改 Windows 执行策略（禁止运行 `Set-ExecutionPolicy`）。
- `scripts/demo.ps1` 提供隔离的虚构演示函数 `Invoke-VisioDemo`（须使用传入本地图标 Master，严禁用客户 VSDX 作为测试输出）。

## `native.ps1` 作业 API 与 COM 约束

```powershell
$helpers = [IO.File]::ReadAllText($HelperPath, [Text.Encoding]::UTF8)
. ([ScriptBlock]::Create($helpers))
$app = Get-VisioApp                 # 默认只连接；需要启动可加 -Create
$doc = Open-Target $app $TargetPath
$backup = Backup-Target $doc $BackupDir   # 未保存编辑默认停止
# 已确认要保留当前编辑时：Backup-Target $doc $BackupDir -SaveCurrentEdits
$page = Get-Page $doc 'Example' -Create
$icon = Put-Node $page 'device-a' $master 3 5 .6 .5
$label = Put-Text $page 'label-a' 3 4.5 2 .4 'LAB-A' 11
$edge = Put-Link $page 'link-a' $icon .5 0 $other .5 1 'RGB(0,140,200)'
Set-Cell $label 'PinX' '3.2 in'
$label.Text = 'Updated label'
$doc.Save()
Export-Page $page $OutputDir
```

- `Put-Node(Page, Name, Master, X, Y, Width, Height)`：有同名形状则仅更新位置/尺寸。
- `Put-Text(Page, Name, X, Y, Width, Height, Text, Size=11, Color, Bold, Align=1)`：文字填充透明，同时设置 `Char.Font='FONT("Arial")'` 与 `Char.AsianFont='FONT("Microsoft YaHei")'`。
- `Put-Link(Page, Name, From, FX, FY, To, TX, TY, Color, Width=1, Dashed)`：按形状局部比例 `GlueToPos` 粘附；强制 `BeginArrow=0`、`EndArrow=0`，修改已有连线不重复新建。
- `Put-FlowLink(Page, Name, From, FX, FY, To, TX, TY, Color, Width=1.6, Arrow=13)`：用独立名称叠加虚线流量箭头，严禁复用物理连线名称。
- `Get-CableColor(Kind)`：按线缆介质配色表返回颜色，不据设备型号推断带宽。
- `Put-Zone(Page, Name, X1, Y1, X2, Y2, Fill)`：区域底色并自动 `$null=$s.SendToBack()` 置底；切勿随后把连线置到区域下面。
- `Reset-Page(Page)`：仅在明确授权重画整页时调用；小修订不用。
- `Export-Page(Page, Directory)`：原生导出 PNG + SVG；只导出变更页。
- **COM 数值与命名约定**：Visio 原点在左下角，单位英寸；`ResultIU` 与 `GlueToPos` 数值参数显式 `[double]`；`Drop` 后写入稳定 `NameU`，不依赖随重建变化的数字 ID 或文字搜索；COM 方法返回 `0` 必须用 `$null=...` 吞掉，防止污染函数返回值。

## 复杂旧图只读取证规范

在 Mac 上先用 `inspect` 确认页名，再用 `render --saved-copy --vm "$VM_NAME" --file "$GUEST_COPY" --page "$PAGE_NAME" --out "$GUEST_OUTPUT_DIR"` 导出磁盘已保存版本。打开原页 PNG 先看设备与分区，再按 PNG 原尺寸放大核对局部，每个局部同时保留设备名、线段和两端端口标注：

- 可使用 `scripts/slice_png.py shapes --vsdx ... --page ... --png ... --out ... [--match ...] [--pad-inches 0.8]`（将左下原点英寸坐标换算为左上原点像素）或 `scripts/slice_png.py grid --cols 3 --rows 2 --overlap 0.15`（均支持 `--dry-run`），或用 `sips --cropToHeightWidth 高 宽 --cropOffset 上 左 原页.png --out 端口局部.png` 手动裁剪放大。密集列、文本框偏移、跨区域框、看似顺号的端口必须逐条沿线检查。
- **设备身份**以原页可见标签和所在位置核对；母版名仅用于识别图标样式。
- **端口配对**分开记录“设备 A / 本端口 / 设备 B / 对端口”与依据。线段止于区域边框时注明“据区域与对齐判读”。连接点只证明实际粘附的一端。文字、端点或归属不清的字段逐项填“待确认”，保留已经读清的另一端。
- **业务走向**须有业务箭头、图例或明确文字佐证。普通连线只能支持设备相邻关系；对实际转发、认证发起方、去回程等缺乏证据的结论填“待确认”。
- **`--saved-copy` 安全边界**：Windows 端在独立私有 Visio 进程打开本地只读临时副本（按启动取得的进程句柄监督导出并回收，正常与超时回执均带实际 `VisioPID`），不触碰原文件；共享盘自定义映射时可用 `--guest-helper` 指向同版本 `scripts/render-copy.ps1`（入口会校验 SHA-256）。若文档已在桌面 Visio 打开且有未保存编辑，用不带 `--saved-copy` 的普通 `render` 从当前会话导出；写图作业仍用 `run`。发生传输超时先核对工作副本与输出，再决定是否补做。

## 三类图、线缆与流量层配色规范

三类图共用同一套节点与坐标（可用同一布局函数生成三页，不为三种图重写三套设备数据；用户只指定某一类图时不扩大范围）：

- **无连线拓扑**：设备、区域、角色与必要地址；不画任何连接线，先确认布局。
- **逻辑拓扑**：在同一布局上画连接、VLAN/VRF、端口、IP 与网关；用 `Put-Link` 绘制，两端强制零箭头。
- **流量分析拓扑**：保留逻辑底图，用独立名称的 `Put-FlowLink` 单独叠加选定业务的去回程虚线箭头、NAT 前后地址与关键路由；普通连接线仍无箭头，每条路径按真实逐跳关系绘制，不因少画节点跳过安全设备，无流量信息不凭空画出路径。

### 线缆介质 RGB 配色速查表

| 类型 | 颜色 | `Kind` |
|---|---|---|
| 100GE 光口 | 淡黄 `#FFD965` | `100ge-optical` |
| 25GE 光口 | 青蓝 `#00B0F0` | `25ge-optical` |
| 10GE 光口 | 绿色 `#00B050` | `10ge-optical` |
| GE 电口 | 黑色 `#000000` | `ge-copper` |
| IB NDR 400G 链路 | 红色 `#C05046` | `ib-ndr400g` |
| 资料未注明介质/速率的连接关系 | 中性灰 `#888888` | `unknown` |

- 颜色仅表示接口速率/介质类别；单模、多模、DAC/AOC 与链路数量另写标签（IB 成束连接按实际资料标 `N×单链路速率`），不从颜色推断带宽，也不据设备型号猜测速率。新项目另有图例时以该项目约定为准。

### 流量层配色规范

- 去程使用橙色 `#F57C00`、回程使用紫色 `#7B2CBF`，配合加粗、虚线、箭头（`Put-FlowLink` 默认 `Arrow=13`）与编号，并与线缆图例分开展示；绝不把介质颜色当作流量方向。

## 快速布局、关键约束与已知故障最短处理

- **先表后图、同级对齐**：先列节点/端口/地址小表再定坐标；同级设备相同 Y、冗余对齐，不把固定层数/台数写死进模板。并行设备各自连上下游，不用小号旁路图标表现成附属设备；堆叠可作单个逻辑容器，端口仍标明成员编号（仍属逻辑图，不冒充每根物理线都画到机箱图标）。
- **标注与图层卫生**：文字避开连线，分支走外侧折线；端口放端点附近，地址/掩码放接口附近，多业务地址用图内紧凑表格；共享地址、成员预留与真实接口地址分清；二层物理口不填三层 IP；未知速率、HA 口/IP、冗余链路不补造；说明直接进图或表正文，不自动加小号斜体脚注；文字填充透明，必要时仅给标签有限白底。`Put-Zone` 置底后保持连线在区域之上。
- **看图与保留页保护**：SVG 透明背景在部分查看器呈黑色，优先看 Visio 原生 PNG，预览 SVG 时需铺白底，不把黑底误判成图形丢失。同名原文件/原页优先；未指定重画整页时不清空现有图。大量只读取证可分工，文档写入保持单写者，不默认并行多 Agent 操作同一 Visio。
- **可选 IP/TLS 桥接边界**：仅当用户明确要求微软 `Microsoft.Visio.Mcp` 或跨机 IP 桥接时才启用 `bridge/`（`mac_relay.py`、`connect.cmd`、`build-peer.ps1`、`VisioPeer.csproj`）；默认绘图与读图仍走 `prlctl` + Windows Visio COM。

| 现象 | 最短处理 |
|---|---|
| VM 为 `suspended`/`stopped` 或终端 `IO_STOPPED` | 只读查一次状态；不反复调用、不自动唤醒，继续本地工作并标明实机待验证 |
| `prlctl` 无法执行或受权限拒绝 | 按宿主授权机制调用，遇到权限拒绝不换接口绕过、不重装或运行 `inittool`、不改 `Set-ExecutionPolicy` |
| `PrlJob_GetResult` / `PrlJob_GetRetCode` 超时或 `exec` 返回 `Invalid argument` | 超时可能出现在写入之后，先核对工作副本、输出预览与 Visio 未保存状态再决定是否补做；确认 `--current-user`、先 `probe`、保持串行、长脚本走共享文件哈希入口 |
| 已打开文档 `Saved=false` | 先检查当前状态；授权保留当前编辑时先保存再备份，不用旧磁盘副本覆盖当前会话 |
| 同一错误反复出现 | 同一错误最多诊断一次、针对性重试一次；不盲目循环重试 |
| COM `InvalidCastException` / 中文字体混杂 | 数值参数显式 `[double]` 并吞掉 COM 返回 `0`；同时设 `Char.Font`（`Arial`）与 `Char.AsianFont`（`Microsoft YaHei`） |
| 桌面窗口验收 vs 文件核验 | `Export-Page` + XML `verify` 仅属文件核验；虚拟机截图可能停在旧帧，仅实际看到更新后的桌面窗口才报告桌面验收 |

## 脱敏边界

本技能不含任何客户图、配置、凭据、真实 IP、设备清单或个人目录。示例仅使用虚构名称与文档保留地址。今后修订技能也不要复制运行中的项目参数、截图、原话或输出日志；任务数据、图标库和生成产物留在对应工作目录。
