# RackTool

RackTool 是一个跨平台、离线优先的 Excel 机柜管理工具。它最终将以统一的 RackCore
连接 CLI、桌面界面和可选的 Agent 工作流，同时把结构化机柜数据作为事实层。

2026-12-06 后续已恢复 [RackTool Skill 行为规范](skills/racktool/SKILL.md) 的完整日常对话管机柜业务习惯（以 `--help` 替代已删除的 `references/` 死链并保留有效相对链接），同时继续保留移除 `projects/racktool/AGENTS.md` 与 `references/` 的消融精简结果，并以 `test_architecture_rules.py` 强制工程分层与排序回归；详见 [2026-12-06 Skill 业务习惯恢复记录](docs/updates/2026-12-06-restore-skill-habits.md)。

2026-12-06 面向代理文本审校与盲法消融后，已用可执行架构边界测试与 SQLite 排序回归替代静态代理手册，并移除冗余的 `AGENTS.md` 与 `references/`；记录见 [2026-12-06 更新](docs/updates/2026-12-06-agent-text-prune.md)。

2026-12-04 源码审查涵盖读图性能、项目恢复、写回和导出。按工作负载拆分的基准、兼容性核对及后续优先级见[性能与边界审查](docs/updates/2026-12-04-performance-and-boundaries.md)。

开发分工自 2026-10-26 起调整为 **本地主开发、云端协作**：用户本地 Astra 可用时在本机实现、
调试和验收；云端接明确分工的审查或独立任务，GitHub 继续保存正式版本。详见
[本地优先开发规范与接管提示词](docs/development/local-first-workflow.md)。源码开发需要本地 checkout
和该工作区的独立 .venv；下面的完整 Skill 安装方式用于日常使用/成品验收，包不会随源码自动更新。
本机接管、源码基线与待验收项见 [2026-10-26 本地接管记录](docs/updates/2026-10-26-local-takeover.md)。
纯改名入口统一与结构化拒绝信息见 [2026-10-26 修复记录](docs/updates/2026-10-26-rename-consistency.md)；
该记录的合成回归不代替真实图和 Excel/WPS 验收。
该修复首次随独立包发布，版本为 `2026.10.28.1`；发布来源、验证范围与更新边界见
[2026-10-28 Skill 发布记录](docs/updates/2026-10-28-skill-release.md)。安装继续使用正式 Release 完整包。
2026-10-30 已用该正式包完成本机 Codex 实际调用和独立新会话恢复的合成验收：同一 SQLite
继续提交待办计划及后续编辑，身份保持；详见 [验收记录](docs/updates/2026-10-30-agent-recovery-acceptance.md)。
该结果不包含真实图、Windows 实机、Excel/WPS 或其他 Agent 软件验收。

## 当前使用方式：Skill + AI 对话

2026-10-14 用户本地验收发现 GUI 排序/缩放控件文字为空，已改以 **RackTool Skill** 为主入口。
GUI 为历史可选客户端，不要求继续使用；旧 headless PASS 不能代表 GUI 人工可用。
AI 负责理解、唯一定位和调用 CLI，RackCore 继续负责确定性解析、冲突检查、备份和写入。

推荐安装版本化独立包：其中包含 RackCore、CLI、Profile 和固定版本纯 Python 依赖，
**本地使用/验收不需要克隆整个 AI-Tools 仓库，也不需要 pip 安装或 Qt**，但仍需 Python 3.11+。
之前的未带版本会话 ZIP 只有说明；正式 Release 的 `RackTool-Skill.zip` 则含 Core 与依赖。
当前正式版本为 [RackTool Skill 2026.12.04.1](https://github.com/Dylanx42/AI-Tools/releases/tag/racktool-skill-v2026.12.04.1)，包含 PR #38 的性能与正确性修复。
普通安装从[安装说明](skills/racktool/INSTALL.md)所列发布链接下载，不拉源码、不在本机构建。

- [Codex / WorkBuddy / TRAE 安装、更新和回滚](skills/racktool/INSTALL.md)
- [三层本地验收规范](skills/racktool/LOCAL_ACCEPTANCE.md)
- [RackTool Skill 行为规范](skills/racktool/SKILL.md)
- [独立包实现与验收记录](docs/updates/2026-10-14-portable-skill.md)

仓库开发者仍可用 `python scripts/install_skill.py` 安装指向源码的开发技能；
这与独立包的 `install.py` 不同，不用于证明脱离仓库运行。安装必须在实际持有本地文件的机器完成。

导出提供两种版面：

```bash
# 保留原机房 Sheet、原 U 轴与布局，追加新设备位置表；Skill 对绑定项目默认用它
python -m racktool export project.sqlite result.xlsx --layout source
# 每个机房独立 Sheet，保留每柜 U 方向，统一单列设备区和样式
python -m racktool export project.sqlite standard.xlsx --layout standard
```

设备位置表第 1 行就是筛选标题，无前三行注释，无来源单元格；U 位单列显示 `21-22U` /
`21U`，“机房”来自原 Sheet 名。原有同名业务页保留，新表自动使用唯一名称。
原版面导出需要当前源文件与项目 Hash/状态一致，先重扫验证再创建独立文件，不改原图。
当前改变与验证见 [ADR-014](docs/decisions/ADR-014-skill-room-export.md)。
实际问题、原版面核对与回归见 [本轮验证记录](docs/gates/room-export-skill.md) 和
[2026-10-14 更新](docs/updates/2026-10-14-skill-room-export.md)。

## 本轮新增工作流（2026-10-15）

自然语言通过 Skill 调用 `conversation query/preview/apply`，可按机房、柜名、设备文字和 U 位
唯一定位，查询空闲区间并审阅/提交同一计划。`sync edit` 支持已有设备显式改高及跨机房移动。
`layout inspect/propose/check` 给陌生布局规则与低置信解释，导入可锁定 `--expected-sha256`。
新导出的设备位置表可用 `position-table preview/apply` 校验后整批回导，保留身份与恢复备份。

回导需保留隐藏 ID/元数据，整表排序；修改 U 范围时同步高度，拒绝增删行和修改状态。
旧版本导出需从现有 SQLite 重新导出后使用。实际 Agent 软件和 Excel/WPS 人工验收独立记录。
详见 [设计与限制](docs/decisions/ADR-016-skill-workflows-and-table-roundtrip.md) 和
[本轮记录](docs/updates/2026-10-15-five-skill-workflows.md)。

## 历史 GUI 与自动化状态

**V0.1～V0.5 automated gates PASS**。V0.1 负责只读扫描，V0.2 负责 YAML Profile，V0.3 负责
稳定身份，V0.4 负责安全写回，V0.5 提供不嵌入 Agent 的本地驾驶舱。旧的表格式 GUI 在 macOS
人工检查中因可用性不达标被拒绝，现已重构为：

- 总览、机柜、设备和异常四个工作页面；
- 单机柜可视化与友好的设备详情；
- 搜索和最多 100 行的有界设备列表；
- 带 RackCore 实时冲突检查的移动抽屉；
- 不提前修改 XLSX 的待同步队列；
- 统一从顶部“同步更改”进入 Safe Sync 批量事务；
- 由 RackCore 生成含“机柜图”和“设备位置表”的独立 Excel 导出，按源工作表的机柜行列关系排布、
  保留多行文字和完整设备框线，设备表可筛选。

标准导出的每个 U 位只有一个宽设备单元格，两侧保留 U 标尺；多 U 设备在同一设备列内纵向合并。
空机柜模板也复用这个 RackCore 导出模块，生成方式见下文。

底层 Reader 当前能够：

- 按原始顺序列出工作表；
- 提取非空单元格、坐标、数据类型和稳定的常见样式签名；
- 提取实际内容范围、openpyxl 报告的维度、合并区域、显式行高和列宽；
- 检测连续整数 U 轴；
- 结合 U 轴与相邻合并标题形成机柜候选；
- 将设备区文本及合并高度映射为 Rack/U/来源范围候选；
- 以确定性 JSON 输出扫描和候选分析结果。

Profile 只描述布局规则，不保存设备业务数据。错误、冲突或低置信度 Profile 不会被静默应用。

候选结果保留置信度和 evidence，**不等于人工确认的业务真值**。重复标题、错误名称、忽略标签、
颜色语义和资产表对账仍需单独验证；synthetic fixture 也不构成真实格式兼容性的证据。

2026-10-08 云端复跑完整套件为 161 passed、0 skipped（已安装两个真实私有 Sheet Golden）；
Ruff、strict mypy 和新版 Qt offscreen 冒烟检查通过。历史 macOS native launch 已完成。
新版 macOS GUI 用户验收、Windows GUI 检查，以及 Microsoft Excel/WPS 实机打开和写回仍为
**MANUAL VALIDATION PENDING**，不能由自动化或启动成功替代。
完整证据见 [V0.5 Integrated Audit](docs/gates/V0.5-integrated-audit.md)。
本轮功能与验证摘要见 [2026-09-16 进度更新](docs/updates/2026-09-16.md)。
云端整合与跨平台检查记录见 [2026-10-08 开发交接](docs/updates/2026-10-08.md)。
单格导出与空模板统一记录见 [2026-10-09 导出优化](docs/updates/2026-10-09.md)。
陌生布局交接能力见 [2026-10-13 分析包](docs/updates/2026-10-13-analysis-package.md)。
新建项目与设备编辑见 [2026-10-13 编辑流程](docs/updates/2026-10-13-project-editing.md)。
本轮压力验证与安全写回见 [2026-10-13 布局与编辑验证](docs/updates/2026-10-13-layout-stress.md)。
2026-10-13 布局与编辑矩阵扩展后，云端完整测试为 **484 passed、0 skipped**；Ruff、strict
mypy 与 Qt offscreen 冒烟通过。144 种生成布局组合和 120 种新建项目场景均通过，详见
[布局编辑验证矩阵](docs/gates/layout-editing-matrix.md)。GUI 接入和实机发布验收继续待完成。

## Windows 便携版（同事测试）

Windows 测试包由仓库的 `RackTool Windows package` 工作流在 Windows runner 上生成，文件名为
`RackTool-windows-x86_64.zip`。从 GitHub Actions 对应运行记录的 **Artifacts** 下载后解压，
双击其中的 `RackTool.exe` 即可运行；不需要安装 Python、Qt 或管理员权限。当前包面向 Windows
x86-64，Windows ARM 可尝试使用系统的 x64 兼容层，但 ARM 原生 GUI 仍需人工验证。

首次使用建议按这个顺序操作：

1. 先复制一份要测试的 `.xlsx`，双击 `RackTool.exe`，点击右上角“打开…”选择副本；不传入文件时会打开空项目。
2. 在“总览”确认机柜排布，在“机柜”查看单柜和 U 位，在“设备”搜索/筛选设备。
3. “异常与冲突”中的项目会给出具体工作表、单元格或范围和处理建议；先按提示修正源 Excel，再重新扫描。
4. 需要给同事或客户一份新表时，点击“导出表格”，保存到新的 `.xlsx`。导出表包含“机柜图”和“设备位置表”，不会覆盖源文件。
5. 只有确认待同步项目无误后，才点击“同步更改”。同步失败会保护源文件，不会把半成品写回 Excel。

项目数据库和运行状态保存在 `%LOCALAPPDATA%\\RackTool`，不会在源 Excel 旁边生成 `.sqlite` 文件；
源 Excel 的恢复备份按应用策略保留并自动清理。更短的同事版说明也随包附在 `QUICK_START.txt` 中。

## 安装与验证

从[功能验证入口与证据表](docs/gates/feature-verification.md)选择源码或独立包入口，按用户路径查找
现有检查、完整流程命令和待验收边界。脚本通过、实际 Agent 调用和 Excel/WPS 验收分别记录。

本地/云端协作见 [当前开发规范](docs/development/local-first-workflow.md)，此前迁移过程见
[历史云端交接记录](docs/development/cloud-workflow.md)。源码开发从项目目录运行
`python scripts/dev.py setup`，然后 `python scripts/dev.py check`；涉及 GUI 才增加 --gui。
真实 Golden 数据接入后，增加 `--require-private`；私有样本与人工验收结果不能由公开测试替代。

需要 Python 3.11 或更高版本：

```bash
python -m pip install -e '.[dev]'
pytest
ruff check .
mypy src
```

本地驾驶舱需要额外安装 Qt：

```bash
python -m pip install -e '.[gui]'
racktool-gui
racktool gui
racktool gui path/to/rack-layout.xlsx
```

`racktool-gui` 和不带路径的 `racktool gui` 默认打开空项目，不会自动载入示例、测试或最近使用的
工作簿；只有用户点击“打开…”或明确传入 `.xlsx` 路径后才读取数据。

GUI 的项目数据库和 Safe Sync 恢复备份默认保存在操作系统的 RackTool 应用数据目录，不会在源
Excel 旁边生成 `.sqlite`、`.sqlite.bak-*` 等实现文件。真实写回前的 Excel 恢复备份仍会保留，
但每个工作簿最多 3 份、最长 30 天；数据库事务备份在成功或成功回滚后立即删除，异常中断残留
最长保留 7 天。应用会在启动或打开项目时自动清理，无需后台常驻进程。旧版同目录项目文件会在
下次打开对应工作簿时经过校验后迁移；内容冲突时不会自动覆盖。

## CLI

```bash
racktool inspect path/to/workbook.xlsx
racktool analyze path/to/rack-layout.xlsx
racktool analysis-package path/to/rack-layout.xlsx path/to/layout-analysis.zip
racktool profile validate path/to/profile.yaml
racktool profile match path/to/rack-layout.xlsx path/to/profile.yaml
racktool profile apply path/to/rack-layout.xlsx path/to/profile.yaml
racktool project import path/to/rack-layout.xlsx path/to/project.sqlite
racktool project import path/to/rack-layout.xlsx path/to/project.sqlite --profile path/to/profile.yaml
racktool project rescan path/to/rack-layout.xlsx path/to/project.sqlite
racktool sync move path/to/rack-layout.xlsx path/to/project.sqlite DEVICE_ID RACK_ID START_U END_U
racktool sync move --commit path/to/rack-layout.xlsx path/to/project.sqlite DEVICE_ID RACK_ID START_U END_U
racktool sync add-device path/to/rack-layout.xlsx path/to/project.sqlite RACK_ID START_U END_U --text "新设备"
racktool sync rename path/to/rack-layout.xlsx path/to/project.sqlite DEVICE_ID --text "更新后的设备文字"
racktool export path/to/project.sqlite path/to/racktool-export.xlsx
racktool gui path/to/rack-layout.xlsx
# 或
python -m racktool inspect path/to/workbook.xlsx
python -m racktool analyze path/to/rack-layout.xlsx
```

命令把 UTF-8 JSON 写到标准输出。输入必须是现有的 `.xlsx` 文件。`inspect`、`analyze` 和
`profile` 不修改源工作簿；`project import` 的 `--profile PATH` 是可选参数。`project import/rescan`
也不写 XLSX，但会创建或更新 SQLite 项目状态。
`sync move`、`sync add-device`、`sync rename` 默认只输出计划；增加 `--commit` 才会在冲突检查、
备份、临时写入、重载校验后事务式更新 XLSX 和 SQLite。新增使用机柜整个连续设备区，改名保留
原 ID、U 范围、合并与样式；注释、超链接、数据验证、命名区域或未知内容相交时拒绝写入。
新增/改名文字按字面量保存，`=` 开头也不会变成公式；移动保留原单元格的文字/公式类型。
非法 XML 控制字符与无效 Unicode 在写入前被拒绝，新建项目也使用同一校验。
`export` 只读取已保存的项目状态，默认新建每机房一个机柜 Sheet 及“设备位置表”的标准 `.xlsx`；机柜图
按照源工作表顺序和每一排的原始列顺序横向排列，不再按固定数量换行，并为合并的机柜标题和设备
区域绘制完整外框。它通过临时文件、重载验证和原子替换生成导出文件，不写源工作簿。命令行默认不覆盖已有导出，确需覆盖时
显式增加 `--force`；GUI 的“导出表格”由系统保存对话框确认文件名，原有 JSON 导出保留在文件菜单。

## 生成空机柜表

安装项目后，在项目目录运行：

```bash
python scripts/generate_empty_racks.py --count 18 --height 42 --output /path/to/empty-racks.xlsx
```

这会生成 A01–A18、B01–B18 两排共 36 个空机柜，每柜 42U，以及空的设备位置表。
`--count` 控制每排数量（1–99），`--height` 控制高度（1–100U）；已有输出文件默认拒绝覆盖，
确需替换时增加 `--overwrite`。脚本仅创建空项目并调用正式导出，不读取已有业务工作簿；设备格、
标尺、边框和保存验证均由 RackCore 统一处理。

## 陌生 Excel 的布局适配

Core/CLI 已支持导出布局分析包：

```bash
racktool analysis-package your-workbook.xlsx layout-analysis.zip
# 需要把完整原文件一并交接时，显式附带；已有输出默认不覆盖
racktool analysis-package your-workbook.xlsx layout-analysis.zip --include-source --force
racktool profile validate layout.yaml
racktool profile apply your-workbook.xlsx layout.yaml
# 先核对 dry-run 的工作表、匹配状态及异常，再导入
racktool project import your-workbook.xlsx project.sqlite --profile layout.yaml
```

ZIP 包含结构、合并区域、U 轴/机柜/设备/位置候选、置信度、异常汇总及源文件 SHA256。
所有内容来自同一份只读快照，原 Excel 和项目数据库不会被改动；不包含尚未同步的修改。
默认不附带原 XLSX，但 JSON **仍包含单元格文字及隐藏工作表，未自动脱敏**，分享前应核对。
人工或 Agent 根据这些材料编写纯布局 Profile，已有命令负责校验和 dry-run；出现歧义时修正
规则，不强行导入。详情见 [ADR-011](docs/decisions/ADR-011-analysis-package.md)。
本轮是 V0.6 的 Core/CLI 交接能力，GUI 的分析包入口、Profile 预览和确认仍待接入。

## 新建项目与设备编辑

可以从零创建持久机柜项目，再添加/编辑设备并生成 Excel：

```bash
racktool project create new-project.sqlite --count 18 --height 42
racktool project add-rack new-project.sqlite C01 --row 3 --height 47
racktool project add-device new-project.sqlite --rack A01 --start-u 41 --end-u 42 --text "核心交换机 2U"
racktool project show new-project.sqlite
# DEVICE_ID 使用上一步输出中的 device_id
racktool project edit-device new-project.sqlite DEVICE_ID --rack B01 --start-u 35 --end-u 36
racktool export new-project.sqlite new-project.xlsx
```

设备文字与位置修改保留原 ID，重叠/越界和重复柜名会被拒绝。命令只更新新建项目 SQLite，
标准导出继续复用 RackCore；请保留 SQLite，重新导入导出文件不等于恢复原项目身份。
本入口只支持未绑定 Excel 的新建项目，不修改已有业务 XLSX；GUI 新建/编辑后续接入。
完整参数和多行文字示例见 [新建项目编辑规范](docs/development/draft-projects.md)。

## 已绑定工作簿的移动与编辑范围

支持在**同一 SQLite 项目绑定的同一个 XLSX 内**，将设备移动到项目已识别的另一机房 Sheet。
源、目标机柜都必须有明确的设备区和 U 映射；按目标机柜自身的升序/降序 U 轴写入，保留稳定身份。

| 入口 | 支持范围 |
| --- | --- |
| `sync move` | 同 Sheet 或跨 Sheet 移动，保持原 U 高度 |
| `sync edit`、对话 `edit` | 同 Sheet 或跨 Sheet 移动，可显式改高、改名；仅改文字时统一生成 rename 计划 |
| `position-table preview/apply` | 新导出位置表可修改机房、机柜、U 范围、高度和名称；绑定项目沿用同一 Safe Sync 保护 |

跨 Sheet 支持不等于任意工作簿都能写入：目标占用、越界、设备区宽度或相对列位置不兼容、
作用范围内受保护元数据，以及无法安全保留的工作簿对象仍会拒绝。跨 Sheet/改高时不自动修改
整柜行高列宽，不支持互占源区域的批量换位。操作前预览，提交时重新核对源 Hash 与项目状态。
不同 Profile 的异构 Sheet 暂分别建项目，不能用跨 Sheet 移动代替跨项目迁移。
完整设计与保护条件见 [ADR-016](docs/decisions/ADR-016-skill-workflows-and-table-roundtrip.md)。

## 明确不支持

当前不包含跨 XLSX/跨独立 SQLite 项目的设备迁移、资产表对账、内嵌 Agent/云 API、
Shape/SmartArt 解析编辑、VBA 或 Office COM。外部 Agent 通过 Skill 调用 CLI 已支持，
不表示 RackCore 或 GUI 内嵌模型服务。

## 批量布局与编辑回归

```bash
python scripts/stress_layouts.py --output /path/to/new-evidence-directory
```

生成并实际验证 144 种布局组合、120 种新建项目场景，输出原始/编辑后/标准导出的样本、独立
expected、CSV、报告和 ZIP。合成样本来自 6 类结构的组合，不冒充行业格式或额外真实 Golden；
24 个坐标布局需要显式 Profile。结果及复现说明见 [布局编辑验证矩阵](docs/gates/layout-editing-matrix.md)。

项目约束和后续设计见[产品需求](docs/product/requirements.md)、
[架构总览](docs/architecture/overview.md)、[数据模型](docs/architecture/data-model.md)和
[路线图](docs/roadmap/ROADMAP.md)。

## Golden Samples

一个真实私有机柜 workbook 中的两类不同 Sheet 布局已在 Git 忽略的 `samples/private/` 完成
人工异常确认、源文件修正、结构审计和 Sheet-scoped expected JSON 回归。资产清单 workbook 只作
独立对账，不是第二个机柜布局 Golden。私有材料不会进入 Git；以后提交公开回归样本前仍需脱敏。

原 V0.1 的 90 racks / 710 device anchors / 710 placements 是历史完整结构审计；本次独立审计的
当前 private regression 为 3 passed，不得把 synthetic fixture 或测试计数改写成额外真实 Golden。

V0.1～V0.5 automated gates 已通过。后续未知布局工作流和 Skill 必须保持相同 regression 绿色，
并继续明确区分自动化结果与待完成的实机人工验证。
