# 按需操作参考

## 调用路径

`visio.py` 只依赖 Python 标准库。`inspect/verify` 在 Mac 本地读 VSDX ZIP；其他命令通过 `prlctl exec <VM> --current-user powershell.exe -NoProfile -EncodedCommand ...` 调用已安装 Visio。

`probe` 先连接现有 COM；未运行则返回状态，不擅自启动。`masters` 和非 VSDX 的 `render` 按需启动 Visio，以 `OpenEx(path,66)` 只读打开参考文档。渲染 VSDX 时，默认先查找当前会话中同路径的文档；若未打开，则通过受监督的独立 Visio 读取磁盘副本。核对已保存的旧图时直接使用 `render --saved-copy`。

`run` 对照本地作业的 SHA-256 后，在 Guest 读取已指定共享路径并运行，避免整段 PowerShell 编成巨长命令参数。作业需要的 helper 同样复制到共享工作目录，不依赖共享整个用户配置目录。中文脚本使用 UTF-8 BOM；无 BOM 也以显式 UTF-8 读取。

这不是取消 PowerShell 安全策略；若组织策略或工具拒绝当前调用，停止该路径并报告限制。用户明确要求原样执行的脚本仍遵守其要求，不套此重写入口。

## native.ps1 API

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

函数参数顺序：

- `Put-Node(Page, Name, Master, X, Y, Width, Height)`：有同名形状则仅更新位置/尺寸。
- `Put-Text(Page, Name, X, Y, Width, Height, Text, Size=11, Color, Bold, Align=1)`。
- `Put-Link(Page, Name, From, FX, FY, To, TX, TY, Color, Width=1, Dashed)`：端点按形状局部比例 GlueToPos；普通线两端箭头强制为0，修改已有链接不会新建重复连接。
- `Put-FlowLink(Page, Name, From, FX, FY, To, TX, TY, Color, Width=1.6, Arrow=13)`：用独立名称叠加虚线流量箭头，不能复用物理线名称。
- `Get-CableColor(Kind)`：返回下述图例颜色，不据设备型号推断带宽。
- `Put-Zone(Page, Name, X1, Y1, X2, Y2, Fill)`：区域底色，自动置底；不要随后把连线置到区域下面。
- `Reset-Page(Page)`：只在已授权重画该页时显式调用；小修订不用。
- `Export-Page(Page, Directory)`：原生 PNG + SVG；只导出变更页。

Visio 原点在左下，单位英寸。`ResultIU` 和 `GlueToPos` 参数显式 `[double]`。`Drop` 后设置原生 shape 的 `NameU`，别依赖会随重建变化的数字 ID 或文字搜索。

## layout-extras.ps1 可选积木

在加载 `native.ps1` 之后按需加载 `layout-extras.ps1`（独立文件，不影响核心 4 脚本）：

- `Put-CableLegend(Page, Name, X, Y, Kinds, Title='Cable Legend', Width=2.6)`：按 `Get-CableColor` 自动生成线缆图例框。
- `Put-FlowLegend(Page, Name, X, Y, OutboundLabel='Outbound', ReturnLabel='Return', Title='Traffic Flow', Width=2.6)`：生成独立橙/紫虚线箭头流量图例框。
- `Put-Table(Page, Name, X, Y, ColWidths, RowHeight, Headers, Rows, FontSize=9)`：以左上角 `($X,$Y)` 锚点生成带浅灰表头和细边框的多地址/端口紧凑表。
- `Put-StackBox(Page, Name, X1, Y1, X2, Y2, Title)`：生成虚线置底的逻辑堆叠/HA 容器框及左上标题。
- `Put-OrthoLink(Page, Name, From, FX, FY, To, TX, TY, Color, Width=1, Dashed)`：直角正交路由普通连接线，仍强制两端无箭头。

## 配套诊断与局部切片

- `scripts/slice_png.py shapes --vsdx ... --page ... --png ... --out ... [--match ...] [--pad-inches 0.8]`：将 VSDX 英寸坐标（左下原点）换算为 PNG 像素（左上原点）并调用 `sips` 裁剪局部；`slice_png.py grid --cols 3 --rows 2 --overlap 0.15` 生成重叠网格切片，均支持 `--dry-run`。
- `scripts/diagnose.py probe-retry --vm "$VM_NAME"`：VM 处于 `suspended`/`stopped` 时直接返回状态码 `3` 不唤醒；运行中遇到 `PrlJob_GetResult: Invalid argument` 自动退避重试一次。
- `scripts/diagnose.py verify-diff --before ... --after ... --keep ...`：识别 Visio 首次重开剥离 `<pp IX='0'/>` 的无害规范化差异与真实图形/文本/几何变动。

## 线缆配色与三视图

以下仅抽取用户确认的绘图约定，不保存参考项目内容。图例和链路标签应与实际资料一致。

| 类型 | 颜色 | Kind |
|---|---|---|
| 100GE光口 | 淡黄 `#FFD965` | `100ge-optical` |
| 25GE光口 | 青蓝 `#00B0F0` | `25ge-optical` |
| 10GE光口 | 绿色 `#00B050` | `10ge-optical` |
| GE电口 | 黑色 `#000000` | `ge-copper` |
| IB NDR 400G链路 | 红色 `#C05046` | `ib-ndr400g` |
| 资料未注明介质/速率的连接关系 | 中性灰 `#888888` | `unknown` |

色彩表示速率/接口介质类别；单模、多模、DAC/AOC和链路数量另写标签，不从颜色推断。IB成束连接按实际资料标 `N×单链路速率`，不能由示例的连接数量推定项目带宽。新项目给了不同图例时，以用户该项目约定为准。

三类图复用节点与坐标：先形成无连线布局，再加普通线得到逻辑图，最后叠加业务路径得到流量图。可用同一布局函数生成三页，不为三种图重新写三套设备数据。默认完整交付按三种命名页组织；用户只指定某种图时不扩大范围。

普通线无 BeginArrow/EndArrow。流量层可用橙色 `#F57C00` 表去程、紫色 `#7B2CBF` 表回程，加粗、虚线、箭头与编号，和线缆图例分开。每条路径按真实逐跳关系绘制，不因少画节点而跳过安全设备。没有流量信息的业务不凭空画出通过路径。

## 快速布局与检查

- 先列节点/端口/地址小表，再写坐标；同级设备相同 Y，冗余对齐，避免为某项目写死“必须三层/四台”。
- 并行设备各自连上下游，不能用小号旁路图标表现成附属设备。堆叠可以作为单个逻辑容器，端口仍明确成员编号；这属于逻辑图，不冒充每根物理线都画到机箱图标。
- 文字避开连线；分支走外侧折线。端口名称放端点附近，地址/掩码放接口附近，多业务地址用表。
- 背景先置底，连线保持在区域之上。文字填充透明；需要遮线时只给标签有限白底，不以大块文本遮断拓扑。
- SVG 透明背景在某些查看器呈黑色。优先看 Visio 原生 PNG；用 SVG 渲染预览时铺白底，不把黑底误判成图形丢失。
- 参考图很大时先看一张全图，再看相关局部；不用反复输出全部 XML/Master 列表。COM 原生渲染优先，不用 imagegen 重画精确IP/端口拓扑。
- 文件验证：原页 XML/关系对比、稳定 shape 名与层级坐标、端口配对、关键地址和箭头。字节不同是复核信号，不自动等同于原图受损。

## 已知故障的最短处理

| 现象 | 下一步 |
|---|---|
| VM为 suspended/stopped 或终端 IO_STOPPED | 只读查一次状态；暂停/关机时不重复exec，不自动唤醒，完成本地工作并记录实机待验证 |
| prlctl 在沙箱中无法 ps / bootstrap | 按宿主授权机制调用；不要重装或运行 inittool |
| exec 返回 Invalid argument | 确认 `--current-user`；短命令先 probe，保持调用串行；长脚本走共享文件哈希入口 |
| 已打开文档 Saved=false | 查当前状态；授权范围内先保存再备份，避免丢用户编辑 |
| COM InvalidCastException | 对数值参数显式 `[double]`，不要把形状连同 COM 返回的 `0` 当数组 |
| 标题中文变成宋体/字体混杂 | 同时设置 `Char.Font` 与 `Char.AsianFont` |
| 页面有图但线消失 | 检查线是否 SendToBack 到区域填充下面 |
| GUI 截图显示旧图但保存结果已更新 | 对照原生导出和文件；GUI 有必要时用当前可用 CUA 刷新验证，不虚报看到结果 |

## 演示

`scripts/demo.ps1` 仅创建隔离的虚构实验文件，使用传入的本地图标 Master，不含客户文件。先用 `masters` 找到可用名称，再在工作目录写短包装作业：读取 helper 与 demo，调用 `Invoke-VisioDemo`。不得用客户 VSDX 作为测试输出。它会共用同一布局生成三种视图，核验无连线页、普通线无箭头、流量线有箭头，以及稳定名称局部修改、备份、导出和原页保留。
