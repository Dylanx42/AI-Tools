# 2026-12-06 — 恢复 Skill 日常业务习惯并保留可执行边界收敛

- **变更触发**：在保留“移除引发超时与 0/6 读取的静态代理手册、以可执行检查替代静态规则”成果的基础上，恢复 [`skills/racktool/SKILL.md`](../../skills/racktool/SKILL.md) 中个人日常对话管机柜所需的完整业务习惯与安全边界。
- **变更内容**：
  - 恢复 [`skills/racktool/SKILL.md`](../../skills/racktool/SKILL.md) 至完整中文行为规范（保留有效 YAML frontmatter、`bundle.json` 独立包与源码开发模式区分、6 步对话闭环、陌生图与位置表回导、全部操作与安全边界及 4 条典型对话示例）。
  - 删除已移除的 `references/{workflow.md,commands.md}` 死链，改为提示通过 `--help`（如 `scripts/run.py --help` / `python -m racktool --help`）查看 CLI 命令与 JSON 参数；将 `INSTALL.md` 与 `LOCAL_ACCEPTANCE.md` 规范为有效相对 Markdown 链接。
  - 继续保留删除触发 300s 超时的 `projects/racktool/AGENTS.md` 与 `0/6` 被打开的 `skills/racktool/references/` 目录。
  - 继续以 [`tests/unit/test_architecture_rules.py`](../../tests/unit/test_architecture_rules.py) 强制执行工程分层边界（`core`/`models`/`persistence`/`profiles` 禁导 GUI/CLI/LLM/COM 模块、禁 Windows 专有调用与硬编码 `C:\`、禁嵌套 `.git` 或追踪私有 `.xlsx`/`.sqlite`、校验 `SKILL.md` 元数据与内部链接）以及 `load_project()` 按 `rack_id` 稳定排序回归。
- **验证与边界**：
  - 自动化检查：在本轮工作树运行 `pytest`（`test_architecture_rules.py`、`test_package_imports.py`、`test_skill_bundle.py`、`test_conversation_loop.py`）、`ruff check`、`mypy src` 与 `.github/scripts/repo_lint.py`。
  - 人工验证边界：本次仅更新 Skill 文档与更新记录，未修改核心解析/写回/导出代码，真实工作簿与 Excel/WPS 外观/打印人工验收边界保持不变。
