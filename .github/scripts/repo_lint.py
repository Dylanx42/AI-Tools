#!/usr/bin/env python3
"""Enforce repository root layout, project slug, workflow path filters, and clean git index."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import subprocess
import sys

ALLOWED_ROOT_ENTRIES = {'README.md', 'AGENTS.md', '.gitignore', '.github', 'projects'}
SLUG_RE = re.compile(r'^[a-z0-9]+(?:-[a-z0-9]+)*$')
FORBIDDEN_SUFFIXES = ('.ds_store', '.dmg', '.zip', '.tar.gz')
FORBIDDEN_DIR_SEGMENTS = {'.venv', '.build', 'dist', '__pycache__'}


def check_repo(root: Path) -> list[str]:
    errors: list[str] = []
    root = root.resolve()

    # 1. Root entries
    for entry in sorted(root.iterdir()):
        # 仅忽略根目录未跟踪的 macOS Finder .DS_Store；若已被 git 跟踪，仍由下文 git ls-files 拦截
        if entry.name in {'.git', '.DS_Store'}:
            continue
        if entry.name not in ALLOWED_ROOT_ENTRIES:
            errors.append(f'Forbidden root entry: {entry.name}')

    # 2. Projects layout, slugs, READMEs, nested .git, and root README links
    readme_text = (root / 'README.md').read_text(encoding='utf-8') if (root / 'README.md').is_file() else ''
    projects_dir = root / 'projects'
    if not projects_dir.is_dir():
        errors.append('Missing projects/ directory')
    else:
        for proj in sorted(projects_dir.iterdir()):
            if proj.name.startswith('.'):
                continue
            if not proj.is_dir():
                errors.append(f'Non-directory inside projects/: {proj.name}')
                continue
            if not SLUG_RE.match(proj.name):
                errors.append(f'Invalid project slug (must be lowercase ASCII hyphen): {proj.name}')
            if not ((proj / 'README.md').is_file() or (proj / 'README_PHASE0.md').is_file()):
                errors.append(f'Project missing README.md or README_PHASE0.md: projects/{proj.name}')
            if (proj / '.git').exists():
                errors.append(f'Nested .git repository forbidden: projects/{proj.name}/.git')
            if f'projects/{proj.name}' not in readme_text:
                errors.append(f'Project not referenced in root README.md: projects/{proj.name}')

    # 3. Workflow path filters
    workflows_dir = root / '.github' / 'workflows'
    if workflows_dir.is_dir():
        for wf in sorted(workflows_dir.iterdir()):
            if wf.suffix.lower() not in {'.yml', '.yaml'}:
                continue
            text = wf.read_text(encoding='utf-8')
            if not re.search(r'^\s+paths\s*:', text, re.MULTILINE):
                errors.append(f'Workflow missing paths filter: .github/workflows/{wf.name}')

    # 4. Tracked forbidden artifacts
    if (root / '.git').exists():
        cp = subprocess.run(
            ['git', '-C', str(root), 'ls-files', '-z'],
            capture_output=True,
            check=False,
        )
        if cp.returncode != 0:
            errors.append(f'git ls-files failed: {cp.stderr.decode("utf-8", errors="replace").strip()}')
        else:
            tracked = [p for p in cp.stdout.decode('utf-8', errors='replace').split('\0') if p]
            for rel in tracked:
                low = rel.lower()
                parts = Path(rel).parts
                if any(seg in FORBIDDEN_DIR_SEGMENTS or seg.endswith('.app') for seg in parts):
                    errors.append(f'Forbidden tracked directory segment in {rel}')
                if low.endswith(FORBIDDEN_SUFFIXES) or Path(low).name in {'auth.json', 'connect.json'}:
                    errors.append(f'Forbidden tracked file: {rel}')
                if 'samples/private/' in rel and low.endswith(('.xlsx', '.sqlite')):
                    errors.append(f'Forbidden tracked private sample: {rel}')

    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    errors = check_repo(args.root)
    if errors:
        for err in errors:
            print(f'ERROR: {err}', file=sys.stderr)
        return 1
    print('repo_lint: OK')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
