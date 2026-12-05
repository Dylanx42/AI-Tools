# AGENTS.md

- 唯一事实来源为远端 `origin/main`；每次只针对一个项目从最新 `origin/main` 开独立分支，经 PR squash 合并后删除临时分支（禁止直接向 `main` 提交或 force-push）。
- 提交前须通过对应项目检查（`.github/scripts/repo_lint.py`、`projects/visio-native/tests`、`projects/racktool/scripts/dev.py check`）。
- 禁止改动无关脏工作区、外部本地参考目录及隐私样本；禁止虚报未经当前会话/实机验证的结果；对外文档与交付物使用中文。
