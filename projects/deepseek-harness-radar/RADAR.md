# DeepSeek Harness Ecosystem Radar

> **用途**：长期跟踪 DeepSeek Harness 官方与插件生态；本文件只维护“当前状态”，每日历史看 `history/YYYY-MM.md`。  
> **当前策略**：只观察 / 比较 / 记录，不安装、下载或运行第三方插件。  
> **最后整理**：2026-12-26  
> **迁移到 AI-Tools**：2026-08-29
>
> **审计范围**：12-13 恢复同步并更新已复核的官方主线；10-08 至 11 月末历史仍有缺口。未更新的社区项目行保留 9 月历史快照（等级与成熟度不代表当前版本已验证），须逐项重审。见 [12 月历史](history/2026-12.md)。

## 状态定义

- 🔥 **P0**：直接影响 Harness / 推理 / Agent Runtime 的关键方向
- 👀 **P1**：值得持续观察，可能影响工作流或生态成熟度
- 🧪 **Candidate**：新发现，先验证持续性与真实价值
- 💤 **Archive**：长期无实质进展、被官方能力取代或价值下降

## 🔥 P0｜Harness / 推理机制

| 项目 / 方向 | 当前判断 | 成熟度 | 最近实质变化 | 下一观察点 |
|---|---|---|---|---|
| Anchored Standard / 动态 Tool Schema | 历史 Harness/Agent Scaffold 研究基线；不默认视为生产能力增强插件，trajectory fingerprint 不等于 Ability | 实验性研究 | 官方 0.3.0 RC 已提供按来源观察指令、有效 Prompt 与工具变化；机制重叠并非性能证明 | 同模型同 Harness Standard/Minimal/Anchored paired A/B、硬指标；历史 98/99/99 与 generic preset 分开，模型 cohort 分开 |
| dsh-routing-suite | 任务分类 → persona/reasoning 路由 → 近距离 Context 注入；官方已提供“动态修改 system prompt 且不破坏 KV Cache”的模型能力面 | 实验性 | `0.1.5-rc.1` 正式收录 opt-in dynamic system-prompt update without KV-cache invalidation | 支持模型范围；cache hit / trajectory / persona A/B；routing-suite 是否复用官方 capability |
| dsh-mcp-lazy | 官方底层支持按需加载，但 Browser per-session mount 尚有未接通报告；第三方差异化待核 | 历史可尝鲜 / 当前兼容未审 | 12-17 #15902 rc.3 作者补丁工具数 72→49，未独立复现 | Browser mount、scope visibility、Schema 成本、fault isolation、任务硬指标 |
| dsh-context | 多 Agent Context/拓扑观察；0.94.1 已适配 rc.1，0.95.3 补齐压缩/裁剪负向差值与注入输入摘要 | 作者/索引声明支持 rc.2 / 独立回归待验 | 12-14 v0.95.3：d7a50f3f、7c31de55；观测完整性改善，非能力增益 | 冷会话投影、缓存失效、分类差值守恒、官方 trajectory 对照 |
| Minimal Harness / byte-stable prompt | 少工具、稳定前缀、压缩输出降低 Harness 干扰 | 实验性 | 官方 0.1.5 将动态 system prompt + KV-cache 保持推进到 RC | 可复现 benchmark；极简 prompt 与动态 prompt 能否同时保持 cache 与身份/约束稳定 |

| Agent Tool Registry / readiness | P0；首次请求工具集合变化与已声明工具执行失败为不同契约问题 | 作者报告 / 未独立复现 | 12-21 #16185 rc.4 33→35；#16151 39 会话中 12 次 bash UNKNOWN_TOOL，版本归因近似 | 首请求 readiness、KV cache 命中、step registry snapshot、热载与恢复一致性 |
| Anthropic 动态工具历史投影 | P0；工具移除后历史引用可导致持续 HTTP 400 | rc.5 作者报告；guard 0.1.0 stub 测试，未真实 wire 验证 | 12-24 #16500；12-25 请求侧 guard，未确认官方修复 | deferred 声明/removal 一致性、跨 Provider、恢复、缓存 |

| Request-time Context projection / pre-send policy | P0；历史选择与强制发送门禁为不同契约；原型未保证请求可重建 | 社区提案 / 未合并确认 | 12-21 #16217 请求投影原型；12-20 #16134 静态审查与 fail-closed 提案 | 日志重建、重试一致性、工具配对、全发送路径覆盖、持久撤销 |

| Provider usage / compaction correctness | P0；异常计量可触发无进展压缩循环 | 单会话作者报告 | 12-22 #16309 rc.4 gateway 异常 usage；12-23 alpha.1 压缩及输出超限重试改进，计量修复未确认；12-26 alpha.2 延迟压缩、保留工具结果 | 计量口径、合理性门禁、压缩进展与恢复 |

| 0.4 Alpha 工具与 Prompt 契约 | P0；工具注册及 PTC Prompt 重构，alpha.2 CUA 指令按需加载与 scoped-repl 收敛，非 Anchored 能力证明 | 官方 Alpha / 未回归 | 12-23 移除 tool-presentation selector，直接声明 registry，调整进度提示；12-26 alpha.2 CUA skill 延迟注入 | 首请求 schema、缓存、同模型 paired A/B、插件迁移 |

| 工具输出 Unicode / 请求合法性 | P0；非法 UTF-16 内容可持久化并持续触发 Provider 400 | alpha.1 单作者报告 | 12-25 #16532；alpha.2 修复未确认 | 输出边界、写入校验、历史投影与恢复 |

## 🔥 P0｜Agent / Runtime

| 项目 / 方向 | 当前判断 | 成熟度 | 最近实质变化 | 下一观察点 |
|---|---|---|---|---|
| 官方 Agent Teams / Subagent Runtime | P0；统一 Agent API 与实验性续跑；rc.1 并发资源耗尽及续跑崩溃循环报告待核 | 官方实验性 / RC | 12-13 #15506 Windows OOM；12-24 #16435 rc.5 macOS 超大会话自动恢复三次崩溃；alpha.1 Agent API 重构；12-26 alpha.2 Fork 当轮 Context 修复、Fiber 卸载取消与等待 | cold resume、幂等、资源释放、恢复退避/上限、ownership/settlement、授权继承 |
| dsh-agent-teams | 社区较成熟的 Leader + Persistent Worker + staged approval；需要重新对齐 0.1.5 Agent/Inbox/Session V3，并与 0.1.6 官方 Agent-Team integration seam 对照 | 可尝鲜 / 需版本匹配 | 官方 0.1.6 Alpha 暴露 Agent Team profile × ACP/JSONL 组合失败，说明“官方实验包”本身也不能作为互操作基准 | rc.2 / alpha.1 实际 boot/复杂任务、one-shot 互操作、与官方 Agent Teams contract 收敛程度 |
| Conductor / Agent orchestration | 多 Agent 编排、依赖与协调；官方 Agent control surface 越来越完整，但等待/恢复与 persistence/surface 互操作仍是关键缺口 | 实验性 | 0.1.6 Alpha 官方 Agent Team profile 在 ACP + JSONL create 阶段出现 integration failure | 状态管理、等待/唤醒、故障恢复、成本可观察性、V3 cold resume、跨 surface persistence |
| iterate-plugin / 自治闭环 | 社区闭环仍待复审；官方 Goal 恢复后停止门禁存在契约偏差报告 | 实验性 / 当前兼容未审 | 12-18 #15998 rc.4 同一会话两次 resume 后提前 blocked，作者源码与日志 | 连续轮次语义、恢复基线、自动停止、错误累积 |

| 计划任务 / 自治授权边界 | P0；授权报告待核；新增持久化失败后 active 状态与计时器不一致 | 作者报告 / 未独立验证 | 12-16 #15796 / #15797；12-19 #16116 Windows rc.4 EPERM 后约 3.5h 未触发，停启恢复 | 授权与所有权、失败告警、退避、幂等送达、持久状态与计时器一致性 |

| Timeline / 后台推理资源治理 | P0；后台报告与前台长上下文请求可能争抢本地推理资源 | 两环境作者观测 / 非独立复现 | 12-18 #16009 双环境竞争；12-23 alpha.1 支持辅助任务独立选模型，尚无资源隔离证明 | 前后台优先级、独立预算、取消传播、退避、同模型 paired A/B |

## 👀 P1｜官方 DSH / Provider / Session

| 项目 / 方向 | 当前判断 | 成熟度 | 最近实质变化 | 下一观察点 |
|---|---|---|---|---|
| 官方 DSH | **主观察 RC：0.3.0-rc.5；前瞻 0.4.0-alpha.2 单独观察，生产基线待评定。** | RC / 未独立回归 | 12-23 rc.5 PowerShell 参数兼容；alpha.1 Agent/工具/压缩 ABI 变更；12-24 rc.5 自动恢复 OOM 报告；#16511 Windows rc.5/alpha.1 Host OOM 三次，根因未定；12-26 alpha.2 全文搜索、压缩、Fork Context 与 Fiber 生命周期变更 | schema/executor 一致性、授权、恢复、第三方 exact-pairing |
| Session V4 / migration & compaction / scalability | P0；新增 durable journal 重复 seq 分支、workspace membership 缺失、冷排序缓存依赖；与既有索引/投影风险分开 | RC / 完整性及规模待验证 | 12-20 补核 #16057 rc.3 三份日志分支重叠、reader fail-closed；#15906 cwd-only membership 缺失，候选补丁有修正；12-21 #16112 rc.4 冷排序 false negative；12-23 #16349 空 ID 写入后拒绝读取；#16292 rc.4 活跃索引 OOM 与作者补丁对照；12-26 alpha.2 官方全文索引，OOM 修复未确认 | writer ownership、durable tail/seq 校验、inbox 恢复竞态、分支保全、strict cold reopen、workspace attach/复用、索引资源隔离、冷/热排序与分页一致性、写入前 ID 校验、增量索引与缓存失效 |
| 官方 DeepSeek Provider | Provider/模型探测继续成熟；此前 `llm-pi-ai` 无效配置导致整个模型设置入口消失的问题已在 0.1.5 RC release notes 明确修复 | RC | `0.1.5-rc.1` 新增 DeepSeek-V41-Flash 默认模型、任意历史 system prompt update；修复失效 pi-ai 配置吞掉模型设置入口，并加强 Base URL 校验 | reasoning token accounting、Gateway dialect、模型 capability negotiation、默认模型切换影响 |
| Codex / ChatGPT Provider | 官方/社区委派路线继续演进；OAR 新版原生 Antigravity 支持为社区候选，不是官方已发布能力 | 社区自测 / 独立回归待验 | 12-15 #15673 rc.2 OAR 0.154.0 补丁，作者报告 Codex 与 Antigravity 三路线通过；12-14 master #10399 pi-ai 1.10.0 | 上游合并、真实账户、权限、one-shot settlement、元数据、跨版本回归 |
| 多模型 Router | 按任务复杂度切模型 / Provider；reasoning token accounting 已成为长期会话路由的新约束 | 早期实验 | 0.1.6 Alpha compaction 报告显示 reasoning model 不能只按总 maxTokens 估算 summarizer 可用输出 | fallback、成本/质量数据、reasoning/output budget、能力探测自动路由 |

## 👀 P1｜插件基础设施 / Security

| 项目 / 方向 | 当前判断 | 成熟度 | 最近实质变化 | 下一观察点 |
|---|---|---|---|---|
| dsh-market | 历史插件生命周期、诊断与恢复能力；官方市场已支持 Git 来源，差异化和兼容待重新核验 | 历史可日常使用 / 当前未审 | 0.3.0-rc.1 官方市场支持 Git 仓库来源（含私有仓库） | 来源信任、权限、失败回滚、版本锁定、真实兼容验证 |
| Compatibility / Upgrade Skills / upstream-radar | 版本准入与实际 ABI 分开；RC→stable 可能出现集中拒绝，需覆盖 manifest/peer/市场预检及既有 Runtime 门禁 | 实验性 / 作者审计待复算 | 12-17 #15901：3956 条声明范围中预测新增 622 条拒绝；非正式版实测 | RC→stable 矩阵、peer 一致性、bundle topology、Host RPC、Session cold recovery、真实运行回归 |
| Plugin Web/RPC extension seam | 0.1.5 RC 出现公开 `connection.rpc.handle()` 系统性失败：第三方 Web/RPC channel 无法注册，POST 落到 SPA fallback 405；agent-side tools可仍正常，容易形成“半兼容”假象 | RC Plugin ABI 回归 | 公开报告已涉及 dsh-mnemon、dsh-vision-router；rc.2 release notes 未声明修复 | rc.2 / alpha.1 exact-tag real-host；authenticated RPC round-trip；Panel/Sidebar 扩展面是否收敛 |
| Doctor / Plugin Clinic | 插件故障诊断与恢复；0.1.6 package topology 让“能 import”不再等于“能作为 profile bundle boot” | 可尝鲜 | 0.1.6-alpha.1 computer-use bundle 缺 manifest 的社区复核指出部分 boot-check 可假绿灯 | bundle manifest、peer duplication、V3/旧 preset/RPC 自动诊断、与 Market 整合 |
| Index / Profile / Distribution | 旧 agents 配置启动失败获 rc.2 官方修复声明；rc.1 插件管理后 bundle inventory 静默缩减报告待核 | RC / 兼容风险 | 12-14 #15554 macOS 单报告 bundle 36→19；rc.2 未明确声明修复该问题 | 升级/启停前后 inventory、配置事务、bundle schema、peer identity、回滚与冷恢复 |
| Web fetch / Proxy SSRF boundary | 0.1.5 支持全局 HTTP(S) proxy，但代理分支 hostname public-address resolution/pinning 风险仍待官方处置 | RC 风险 / 待官方处置 | 2026-09-09 社区报告；rc.1 tag 复核可见 proxied branch 直接 `requestVia` | rc.2/0.1.6 是否变化；proxy-side DNS policy/allowlist；NO_PROXY/企业代理语义 |
| Storage JSON legacy bootstrap | 0.1.5-alpha.1 有 legacy bootstrap record key 未校验导致 path traversal / arbitrary write 的公开报告；暂未见明确修复结论 | 待确认安全风险 | 2026-09-09 新报告 | 0.1.6 代码核验、官方安全响应、legacy migration 默认可达性 |
| oh-my-dsh | DSH Distribution 层探索 | 很早期 | 社区 upgrade/compat 方法已覆盖 RC/Alpha 多走廊 | 持续维护、0.1.6 package topology、真实降复杂度能力 |

| 本地 Sandbox / 认证 / 插件审批 / CUA | P0 安全审计主线；五项本地边界报告，非未认证远程攻击 | 作者验证 / 官方未确认 | 12-18 #15987 macOS 隔离环境，后三项 fixture；候选修复未确认合并 | 威胁模型、版本对应、跨平台拒绝测试、审批与撤销 |

## 👀 P1｜工具 / 生态兼容

| 项目 / 方向 | 当前判断 | 成熟度 | 最近实质变化 | 下一观察点 |
|---|---|---|---|---|
| dsh-cc-ecosystem | 官方已支持导入 Codex/Claude Code MCP，不能等同完整插件/Mods 兼容；社区差异化待验证 | 历史早期 / 当前未审 | 0.3.0-rc.1 官方 MCP 导入及连接器 | 真实 hooks/skills/mods/agent API 能力矩阵与 exact-pairing |
| BrowserSkill | 浏览器登录态 + browser tools / 人工接管；0.1.6 官方 browser-use 已暴露 package identity 与 MCP fault-isolation 问题 | 可尝鲜 / Alpha integration 风险 | 0.1.6-alpha.1 Playwright MCP 首连失败可中止整个 Session；browser-use runtime duplicate `dsh-scope` 可破坏多 Session | 权限、安全、MCP fault containment、scope identity、Session lifecycle |
| SSH / Remote / Ops | 官方远程鉴权已扩展；重连后审批恢复存在活性风险，非已证实权限绕过 | RC / 第三方未审 | 12-15 #15679 rc.2 单报告：旧审批卡提交被 peer 校验拒绝，Host 继续等待 | 重连审批失效/重绑定、取消、凭证、安全审计、最小权限 |
| Memory / Soul | 跨 Workspace Memory / 身份 / 检索注入仍有价值，但 V3 严格迁移已证明第三方 durable event 会反向影响历史可加载性 | 实验性 / 需严格 durable-event contract | `dsh-evolve v0.5.2` 修复 notice 注入缺 `source.summary`；旧 Harness 宽松、0.1.5 V3 migration 严格 | V3 event schema；注入 metadata；误记/污染；迁移前审计与修复 |

## 👀 P1｜Web / TUI / Desktop

| 项目 / 方向 | 当前判断 | 成熟度 | 最近实质变化 | 下一观察点 |
|---|---|---|---|---|
| DSH-better-sidebar | 官方 0.1.5 Sidebar 已进入 RC，社区侧栏插件与官方能力重叠显著上升 | 可日常尝鲜 / 差异化承压 | RC1 Sidebar 支持多标签、分栏、全屏与多格式文件预览/交付 | 第三方页面、Session branching、多 Workspace、终端 park；Host RPC seam |
| dsh-TUI | 正从终端客户端向可承载第三方插件的前端 Runtime 演进 | 可日常尝鲜 | 公开 API/test-utils、toast、permission preset、runtime theme plugin | 0.1.5-rc.2 / 0.1.6-alpha.1、Session V3、Agent/Inbox、长期多 Agent |
| dsh-web-ui | Remote/Git/SSH/Doctor/Task UI 综合增强 | 可尝鲜 | 官方 Sidebar/文件交付进入 RC，重叠进一步增加 | 0.1.6、复杂度、安全、官方能力重叠后的不可替代功能 |
| Desktop wrappers | 官方 Desktop 为 Runtime/Distribution 主线；CUA 默认启用不等于授权；更新静默回退待核 | 官方 RC / 第三方未审 | 12-18 #15994 Windows 同机四次更新失败，最新 rc.3→rc.4；#15987 CUA 边界审计待核 | 更新版本回读、持久失败通知、权限、取消清理、跨平台回归 |
| dsh-mobile | 移动端安全入口 | Alpha | HTTPS、配对、证书 pinning、LAN discovery | 0.1.6、安全审计 |

## 🧪 Candidate

| 项目 / 方向 | 为什么进入候选 | 当前风险 / 下一观察点 |
|---|---|---|
| dsh-compaction-ggrc | 12-24 v1.1.0 作者回放：298 steps、256K、输入约 -44%、报告 cache hit 98.65%；可逆折叠/按需召回 | 作者自测；源码/提交及 exact-tag 回归待核；真实缓存、跨任务硬指标、cold reopen/fork/卸载 |
| dsh-durable-context | Context reclamation / durable working-state；把保存状态与安全回收旧 Context 分开 | 很新；RC Session V3、system/message、workspace 隔离 |
| dsh-subagent-contract | 重读父/子 Session 日志验证 durable parent/depth/admission/follow-up/report | Research preview；重点验证 RC ownership/Inbox、V3、cold recovery、one-shot 互操作 |
| dsh-provider-passport | 对自建 / 企业 OpenAI-compatible Provider 做 request-dialect 预检，并映射 Harness compat 字段后真实 runtime 验证与回滚 | Preview；RC custom-model/settings、真实网关样本量、误判、最小变更与回滚边界 |
| dsh-plugin-hub / dsh-mcp-manager | Workspace MCP 收敛为 `ws_mcp_search` / `ws_mcp_call` | 继续比较 timeout、provider fault containment、安全、Schema 成本与 dsh-mcp-lazy |
| dsh-auto-maintenance | 插件自检、快照、失败回滚、rescue | 权限重；RC Session V3 / 不可降级读取与 0.1.6 package topology 是重要检验面 |
| dshvm | DSH 多版本切换与按版本隔离 `$DSH_HOME`，直接对应 RC/Alpha 并行与升级污染风险 | 很新；重点验证凭据/Session copy、跨平台、0.1.6 Alpha 隔离与回滚可靠性 |
| dsh-plugin-upgrade | 锁定 0.1.3-alpha.1→0.1.5 迁移走廊，提供只读 seam scanner + on-demand upgrade skill；报告使用 40 个真实插件仓做 seam 语料 | 需继续覆盖 `0.1.5-rc.2`→`0.1.6-alpha.1` bundle/peer topology 与 real-host gate |
| dsh-sandbox-escalation-fix | 针对 Full Access / delegated Subagent 重复 escalation；多份独立复现并给出 rc.2 compatibility | 重点看官方 session-aware Tool Schema projection / same-mode normalization、跨模型 A/B、real-host retry/token 数据 |

| SFWorker 往返优化 Scaffold | #16430 rc.4 作者三组交替对照，探索/规划调用中位数 -50%/-40% | 仅研究线索；源码、模型配置、正确率及独立复现待核，不作生产候选 |

## 官方 DSH 近期里程碑

| 时间 | 版本 / 变化 | 观察意义 |
|---|---|---|
| 2026-08-13 | 0.1.0 RC 系列快速公开 | npm family / plugin 生态加速 |
| 2026-08-19 | 0.1.0-rc.8 | 官方 experimental Agent Teams |
| 2026-08-21 | 0.1.1-rc.1 / rc.2 | Vision / Attachment / Files API 统一化 |
| 2026-08-27 | 0.1.2-alpha.1 | PTC rename、Session/Plugin ABI 明显重构 |
| 2026-08-30 | 0.1.2-alpha.2 | 0.1.2 进入 npm alpha cohort，兼容测试可重复化 |
| 2026-08-31 | 0.1.2-alpha.3 | 长会话/图片投递增强；移除 SQLite Session backend |
| 2026-09-01 | 0.1.2-alpha.4 | Session event seq / log offset contract 拆分 |
| 2026-09-02 | 0.1.2-alpha.5 | RC 前最后一轮 ABI/依赖兼容暴露 |
| 2026-09-03 | 0.1.2-rc.1 | 0.1.2 首个候选版本；Session 按需读取 API、双向 Subagent `send_message`、Remote API 统一 |
| 2026-09-04 | 0.1.3-alpha.1 | SessionHandle + async agentLoop + Session lock + Session v2；修复空 tool-call ID/name 污染 |
| 2026-09-08 | 0.1.3-alpha.2 | 长会话/恢复性能；continuable Subagent 控制面；Web 断线恢复 |
| 2026-09-08 | 0.1.5-alpha.1 | Session V3、dynamic system prompt/KV cache、Agent/Inbox API、官方 Sidebar |
| 2026-09-09 | 0.1.5-alpha.2 | Sidebar 文档预览/Deliverables、Panel API、minimal 默认工具调整、Agent Teams npm 包 |
| 2026-09-10 | 0.1.5-rc.1 | 0.1.5 首个 RC：V3/Agent/Sidebar/Provider 能力进入候选线；修复空 tool-call identity、失效 pi-ai 设置入口、MCP 重复 cursor；新增 DeepSeek-V41-Flash 默认模型与任意文件上传 |
| **2026-09-10** | **0.1.5-rc.2** | **当时稳定候选主基线；历史里程碑** |
| **2026-09-15** | **0.1.6-alpha.1** | **当时前瞻开发线；官方 package/bundle/peer topology、Agent Team × ACP/JSONL、Browser/MCP/Desktop integration seam 已出现真实回归，不作为日常基线** |

| 2026-11-18 | [0.2.2-rc.5](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.2.2-rc.5) | 上一代 RC 对照 |
| 2026-12-05 | [0.2.3-alpha.4](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.2.3-alpha.4) | 实验性 Session auto-resume、PTC 恢复与结算诊断 |
| 2026-12-11 | [0.3.0-alpha.1](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-alpha.1) | ctx.agents / SessionData 重构、配置热载修复、MCP 导入 |
| **2026-12-12** | **[0.3.0-rc.1](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-rc.1)** | **主观察 RC；官方连接器、MCP lazy、Remote 鉴权、Git 插件源、实验性续跑/任务树；非生产认证** |

| **2026-12-14** | **[0.3.0-rc.2](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-rc.2)** | **上一观察 RC；旧 agents Profile 启动修复、Computer Use 配置与辅助程序签名；未独立回归** |

| **2026-12-16** | **[0.3.0-rc.3](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-rc.3)** | **上一观察 RC；CUA 默认启用、Chat 工具隔离与部分输入/截图修复；未独立回归** |

| **2026-12-17** | **[0.3.0-rc.4](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-rc.4)** | **上一观察 RC；Bash 参数兼容修复，未独立回归** |
| 2026-12-23 | [0.3.0-rc.5](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-rc.5) | 主观察 RC；PowerShell 兼容与后台状态 |
| 2026-12-23 | [0.4.0-alpha.1](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.4.0-alpha.1) | 前瞻线；辅助模型、压缩、Agent/Registry ABI 重构，非生产基线 |
| 2026-12-26 | [0.4.0-alpha.2](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.4.0-alpha.2) | 全文搜索、压缩策略、Fork Context、Fiber 生命周期、PTC/Agent ABI；前瞻线 |

## 当前长期主线

1. **动态能力暴露**：Anchoring、Tool Schema、MCP Lazy、Context/Persona Router、dynamic system prompt / KV-cache-preserving capability；sandbox escalation 字段是否按 Session capability 动态投影。
2. **多 Agent 治理**：Agent Teams、Subagent durable relation、Agent ownership / Inbox、跨 surface/persistence create→prompt→persist→cold resume、nested waiting/continuation、Steer、usage/成本。
3. **版本兼容基线**：主观察 RC **0.3.0-rc.4**，上一代对照 **0.2.2-rc.5**；生产基线待评定。重点验证 ctx.agents、SessionData、插件来源与授权、MCP lazy、cold resume 与第三方 exact-pairing。
4. **Runtime / Security**：Session migration/lock/compaction/writer correctness、reasoning-token budget、MCP fault isolation、sandbox schema projection、proxy/web-fetch SSRF、storage migration path safety。
5. **插件生命周期**：Market、Doctor、upgrade skill、rollback、diagnostics、供应链与 Profile/Distribution；新增 package physical identity / bundle manifest 检查。
6. **前端 Runtime 平台化**：官方 Sidebar 与 TUI/Web/Desktop/Browser/Computer-use 的第三方 Runtime、native packaging 与 Session 生命周期逐渐重叠。

## 现在最值得长期盯的对象

1. Anchored Standard / 动态 Tool Schema / dynamic system prompt
2. dsh-routing-suite
3. dsh-mcp-lazy + MCP Runtime fault isolation
4. 官方 Agent Teams vs dsh-agent-teams / Agent ownership / Inbox / cross-surface persistence
5. dsh-context 与 SessionData / Agent API compatibility
6. **0.3.0-rc.4 Session migration/writer/compaction/scalability + Agent API/恢复 correctness（rc.3 回归对照）**
7. dsh-market + Doctor / Compatibility / dsh-plugin-upgrade
8. Web fetch / Proxy / Storage security boundary
9. Codex / ChatGPT Provider exact-pairing 与真实请求恢复
10. dsh-sandbox-escalation-fix / session-aware sandbox Tool Schema
11. dsh-TUI / better-sidebar / Web UI / Desktop / Browser / Computer-use Runtime 收敛

## 维护规则

- 每天只把**实质增量**写进 `history/YYYY-MM.md`。
- `RADAR.md` 只在当前判断变化时更新。
- 新项目先 Candidate，持续有真实代码 / Release / 兼容验证后再升 P1/P0。
- 普通 Fork、纯换皮、一次性 Demo、Star 波动默认过滤。
- 长期无进展或被官方取代的项目进入 Archive，但历史不删除。
- 当前只观察，不安装 / 下载 / 运行第三方插件。