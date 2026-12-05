---
name: visio-native
description: 通过 macOS Parallels Desktop 调用 Windows Visio 原生 COM，创建或修改可编辑网络拓扑、在原 VSDX 增页、复用本地图标并导出预览。适用于明确使用 Visio/PD 的绘图任务。
---

# Visio 原生快速绘图

Mac 默认使用 Parallels 调 Windows Visio COM。优先 **本地读 ZIP → 一次 COM 批量修改 → 原生导出 → 看图修局部**。用已安装 Visio，不把栅格图包装成 VSDX。GUI 仅用于 COM 无法覆盖的交互或用户要求的桌面验收。

## 最短工作流

1. 读项目约定、确认目标页与参考图，备份到用户工作目录。先用 `inspect` 看页名/ID/数量，避免把完整 XML、Masters 或旧会话塞入上下文。
2. `probe` 一次取得运行中 Visio、已打开文档、保存状态和共享盘。`prlctl` 用已观察到的 VM 名及 `--current-user`。不要假定共享盘符。
3. 有参考图时只导出相关页看图；`masters --match ...` 只找需要的图标。复用本地 VSS/VSSX 或参考文档 Master，图标标签仍写实际设备，不继承参考项目数据。
4. 先定**逻辑层级/并行关系**，再定坐标、连线和端口/IP。完整交付按无连线、逻辑、流量分析三类组织，共用一套设备坐标；只要求某一页时只做该页。结构变动才重画指定页；小修改用稳定 `NameU` 定点更新。
5. 在工作目录写一个短 PowerShell 作业，加载 `native.ps1`，一次完成 Drop、连线、标注、Save、Export。同一VM的COM调用串行，不同时发起多个prlctl；不要每个形状调用一次工具；函数返回只输出 Shape，COM 返回的 `0` 必须吞掉。
6. 看 PNG（必要时局部放大），按受影响部分修正；核对接口地址/掩码、端口配对、去回程和未授权页。完成后同步现有台账/交付包，沿用原文件。

## 直接执行，无需先读脚本源码

下面路径是变量占位，不是机器固定路径。`run` 执行的是已审查的本地作业，需先把作业和依赖复制到工作目录对应的共享路径。

```bash
python3 "$SKILL_DIR/scripts/visio.py" inspect "$DRAWING"
python3 "$SKILL_DIR/scripts/visio.py" probe --vm "$VM_NAME"
python3 "$SKILL_DIR/scripts/visio.py" masters --vm "$VM_NAME" --file "$GUEST_STENCIL" --match '交换机|防火墙' --limit 12
python3 "$SKILL_DIR/scripts/visio.py" render --vm "$VM_NAME" --file "$GUEST_REFERENCE" --page "$PAGE_NAME" --out "$GUEST_OUTPUT_DIR"
python3 "$SKILL_DIR/scripts/visio.py" run --vm "$VM_NAME" --script "$LOCAL_JOB" --guest-script "$GUEST_JOB"
python3 "$SKILL_DIR/scripts/visio.py" verify --before "$BACKUP" --after "$DRAWING" --keep "$UNCHANGED_PAGE"
```

只有编写作业或遇到故障时读 [操作参考](references/workflow.md)。完整虚构演示见 `scripts/demo.ps1`；API 函数签名在操作参考中。如需图例框、紧凑地址表、堆叠容器或正交连线，可在作业中按需加载 `scripts/layout-extras.ps1`；需要同步或校验双端安装时使用 `scripts/sync_skill.py`。

## 读复杂旧图

在 Mac 上先用 `inspect` 确认页名，再用 `render --saved-copy --vm "$VM_NAME" --file "$GUEST_COPY" --page "$PAGE_NAME" --out "$GUEST_OUTPUT_DIR"` 导出磁盘版本。打开原页 PNG 看设备与分区，然后按 PNG 原尺寸放大，每个局部同时保留设备名、线段和两端的端口标注。Mac 可用 `scripts/slice_png.py shapes`（按 VSDX 设备坐标自动切局部）或 `scripts/slice_png.py grid`（重叠网格切片），也可用 `sips --cropToHeightWidth 高 宽 --cropOffset 上 左 原页.png --out 端口局部.png` 手动生成局部，再打开核对。密集列、文本框偏移、跨区域框、看似顺号的端口都要逐条沿线检查。

- 设备身份以原页可见标签和所在位置核对。母版名仅用于识别图标样式。
- 分开记录“设备 A / 本端口 / 设备 B / 对端口”和依据。线段止于区域边框时注明“据区域与对齐判读”。连接点只证明实际粘附的一端。文字、端点或归属不清的字段逐项填“待确认”，保留已经读清的另一端。
- 业务走向须有业务箭头、图例或明确文字。普通连线只能支持设备相邻关系。对实际转发、认证发起方、去回程等缺乏证据的结论填“待确认”。

`--saved-copy` 对已保存的 VSDX 使用 Windows 本地只读临时副本，独立启动 Visio，再通过文件找到已打开的 COM 文档。Windows 端监督打开、导出和退出，超时后按本次启动时保留的进程句柄回收。正常回执和读取超时回执带实际 Windows PID。共享目录使用自定义映射时，可用 `--guest-helper` 指定同版本 `scripts/render-copy.ps1` 的 Windows 路径，入口会核对脚本 SHA-256。已打开且有未保存编辑的文档，可用不带该选项的 `render` 从当前 Visio 会话导出。写图作业仍用 `run`。发生传输超时时先核对工作副本和输出，再决定是否补做。

## 三类图与连线约定

- **无连线拓扑**：设备、区域、角色与必要地址；不画任何连接线，先确认布局。
- **逻辑拓扑**：在同一布局上画连接、VLAN/VRF、端口、IP和网关；普通线两端都不加箭头。
- **流量分析拓扑**：保留逻辑底图，单独叠加选定业务的去回程箭头、NAT前后地址和关键路由。普通连接线仍无箭头，只有流量线有箭头。

用 `Put-Link` 画普通线；它清除已有两端箭头。用独立名称的 `Put-FlowLink` 画流量层。线缆类型的颜色按[配色规则](references/workflow.md#线缆配色与三视图)；流量层使用另一组颜色、虚线/线宽及独立图例，不把介质颜色当流量方向。

## 关键约束与省时规则

- 同名原文件/原页优先；未指定重画整页时，不清空现有图。助手自己生成的页可按用户要求重排，原总图仍保留。
- 打开文档有未保存编辑时先检查；如任务已授权保留当前编辑，可保存后备份，不用旧磁盘副本覆盖当前会话。不要给每次普通修改增加确认步骤。
- 原生网络图标、小比例、对齐设备、就近端口/IP；先正确区分并行/串联，再做美化。未知速率、HA口/IP、冗余链路不补造。二层物理口不填三层IP；同一子接口多地址能力按实机资料处理。
- 多地址用图内紧凑表格；共享地址、成员预留与真实接口地址分清。说明直接进图或表正文，不自动加小号斜体脚注。
- 不默认并行开多个 Agent 操作同一 Visio。大量只读取证可分工，文档写入保持单写者。
- 只有用户明确要求微软 Visio Desktop MCP 或跨机 IP 桥接时才启用 [IP 桥接说明](bridge/README.md)；常规绘图仍走默认 Parallels `prlctl` + COM 路径，同一工作图保持单写者。
- `PrlJob_GetResult` / `PrlJob_GetRetCode` 错误和超时都可能出现在写入之后，先核对工作副本、输出预览和 Visio 未保存状态，再决定是否补做；只读探测及保留页 XML 核验也可借助 `scripts/diagnose.py`（`probe-retry` / `verify-diff`）快速分诊。
- 同一错误最多诊断一次、针对性重试一次；遇到工具权限拒绝不换接口绕过。Windows 执行策略保持原样，不运行 `Set-ExecutionPolicy`。VM挂起/关闭时不反复调用、不自动唤醒，继续本地工作并标明实机验证状态。
- Native Export + XML 核验是文件验证；只有实际看到更新后的窗口才报告桌面验收。虚拟机截图可能停在旧帧。

## 脱敏边界

本技能不含任何客户图、配置、凭据、真实IP、设备清单或个人目录。示例仅使用虚构名称和文档保留地址。今后修订技能也不要复制运行中的项目参数、截图、原话或输出日志；任务数据、图标库和生成产物留在对应工作目录。
