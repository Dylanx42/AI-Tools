# 2026-12-06 — 面向代理的文本审校与可执行边界收敛

- **变更触发**：依据 3×3 盲法消融实验结论：带有 `projects/racktool/AGENTS.md`“按顺序先读 7 份文档”指令的完整文本组（A）在 3 次隔离运行中 3/3 触发 300s 超时且中位数仅 `89.0`，而移除 Skill/项目 `AGENTS.md` 的极简根指令组（C）0/3 超时（中位数耗时 `232.3s`）、探针 60/60 满分且中位数同样 `89.0`；同时 `skills/racktool/references/{workflow.md,commands.md}` 与 `SKILL.md` 在 A+B 共 6 次有效运行中均 `0/6` 被打开。
- **变更内容**：
  - 新增 [`tests/unit/test_architecture_rules.py`](../../tests/unit/test_architecture_rules.py)：用可执行 AST/Git 检查替代原本写在项目 `AGENTS.md` 的分层约束（`core`/`models`/`persistence`/`profiles` 禁止导入 GUI/CLI/LLM/COM 模块、禁止 Windows 专有调用或硬编码 `C:\` 路径、禁止嵌套 `.git` 或追踪私有 `.xlsx`/`.sqlite`、校验 `SKILL.md` 元数据与内部链接），并针对消融复现的 FM-4 故障新增 `load_project()` 按 `rack_id` 稳定排序回归测试。
  - 删除项目级 `AGENTS.md` 及 `0/6` 被打开的 `skills/racktool/references/{commands.md,workflow.md}`。
  - 将 `skills/racktool/SKILL.md` 收敛为满足独立包索引测试（`test_skill_bundle.py`）的最小 YAML 元数据与 `--help` 入口，保留发布流水线所需的 `INSTALL.md` 与 `LOCAL_ACCEPTANCE.md`。
  - 清理 [`docs/gates/feature-verification.md`](../gates/feature-verification.md) 中对已删除参考文档的断链，改指 `--help`。
- **验证与待办**：
  - 自动化验证：本地 `.venv` 下 `pytest`（架构规则、导入契约、独立包与对话循环测试）、`ruff check .`、`mypy src` 与 `repo_lint.py` 全部通过；GitHub Actions `racktool-checks.yml`（Ubuntu/macOS/Windows）覆盖全量单测与检查。
  - 人工验证边界：本次未修改 Excel 写回或 GUI 代码，原有真实样本与 Excel/WPS 人工验收边界保持不变。
