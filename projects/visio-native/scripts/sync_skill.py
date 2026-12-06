#!/usr/bin/env python3
"""安装、同步、清理缓存并校验 visio-native 技能目录一致性（仅使用 Python 标准库）。"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

# 扫描文件清单与检查失效条目时跳过的目录；受保护目录绝不允许被 rmtree 删除。
PROTECTED_DIRS = {'.git', '.venv'}
SKIP_SCAN_DIRS = {'__pycache__', 'bin', 'obj', '.git', '.venv'}
STALE_CACHE_DIRS = {'__pycache__', 'bin', 'obj'}
IGNORE_FILES = {'.DS_Store'}


def emit(value):
    print(json.dumps(value, ensure_ascii=False, separators=(',', ':')))


def _has_protected_part(rel_parts: tuple[str, ...]) -> bool:
    return any(part in PROTECTED_DIRS for part in rel_parts)


def iter_clean_files(root: Path):
    files = []
    for path in root.rglob('*'):
        if not path.is_file():
            continue
        rel_parts = path.relative_to(root).parts
        if any(part in SKIP_SCAN_DIRS for part in rel_parts):
            continue
        if path.name in IGNORE_FILES or path.suffix == '.pyc':
            continue
        files.append(path.relative_to(root).as_posix())
    return sorted(files)


def sha256_bytes(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def find_stale_artifacts(root: Path):
    """查找受管目录内的构建/字节码缓存（跳过 .git、.venv 子树与符号链接）。"""
    stale_dirs = []
    stale_files = []
    if not root.exists():
        return stale_dirs, stale_files
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        cur = Path(dirpath)
        kept_dirs = []
        for dname in sorted(dirnames):
            full_dir = cur / dname
            if dname in PROTECTED_DIRS or full_dir.is_symlink():
                continue
            if dname in STALE_CACHE_DIRS:
                stale_dirs.append(full_dir.relative_to(root).as_posix())
            kept_dirs.append(dname)
        dirnames[:] = kept_dirs
        for fname in sorted(filenames):
            full_file = cur / fname
            if full_file.is_symlink():
                continue
            if full_file.suffix == '.pyc' or fname in IGNORE_FILES:
                stale_files.append(full_file.relative_to(root).as_posix())
    return sorted(stale_dirs), sorted(stale_files)


def validate_sync_target(source: Path, target: Path):
    """校验同步目标安全性，防止误删根目录、用户主目录、源码目录、Git/非技能目录及符号链接写穿。"""
    if target.is_symlink():
        raise ValueError(f'Refusing symlink sync target: {target}')

    src = source.resolve()
    tgt = target.resolve(strict=False)
    home = Path.home().resolve()

    if tgt == tgt.parent:
        raise ValueError(f'Refusing root directory as sync target: {target}')
    if tgt == home:
        raise ValueError(f'Refusing home directory as sync target: {target}')
    if tgt == src or src in tgt.parents or tgt in src.parents:
        raise ValueError(f'Refusing source or ancestor/descendant of source as sync target: {target}')

    if target.exists():
        if not target.is_dir():
            raise ValueError(f'Sync target exists and is not a directory: {target}')

        # 顶层先拦截任何 .git（目录、worktree 文件或符号链接）。
        if (target / '.git').exists() or (target / '.git').is_symlink():
            raise ValueError(f'Refusing sync target containing .git: {target}')

        # 全树遍历（不跟随符号链接）：跳过合法 .venv 目录，拒绝任何内嵌 .git 或符号链接条目。
        for dirpath, dirnames, filenames in os.walk(target, followlinks=False):
            cur = Path(dirpath)
            if '.git' in dirnames or '.git' in filenames:
                raise ValueError(f'Refusing sync target containing .git: {target}')

            kept_dirs = []
            for dname in dirnames:
                full_dir = cur / dname
                if dname == '.venv' and not full_dir.is_symlink():
                    # 合法虚拟环境内部允许保留 Python 符号链接（如 .venv/bin/python），跳过其子树。
                    continue
                if full_dir.is_symlink():
                    raise ValueError(f'Refusing symlink directory inside sync target: {full_dir}')
                kept_dirs.append(dname)
            dirnames[:] = kept_dirs

            for fname in filenames:
                full_file = cur / fname
                if full_file.is_symlink():
                    raise ValueError(f'Refusing symlink file inside sync target: {full_file}')

        if any(target.iterdir()):
            skill_md = target / 'SKILL.md'
            if skill_md.is_symlink() or not skill_md.is_file():
                raise ValueError(f'Refusing non-empty target without regular SKILL.md: {target}')
            try:
                lines = skill_md.read_text(encoding='utf-8').splitlines()
            except UnicodeDecodeError as exc:
                raise ValueError(f'Target SKILL.md is not valid UTF-8: {skill_md}') from exc
            if not lines or lines[0].strip() != '---':
                raise ValueError(f'Target SKILL.md missing YAML frontmatter opening ---: {skill_md}')
            has_valid_name = False
            has_closing = False
            for line in lines[1:]:
                if line.strip() == '---':
                    has_closing = True
                    break
                if re.match(r'^name:\s*visio-native\s*$', line):
                    has_valid_name = True
            if not (has_closing and has_valid_name):
                raise ValueError(f'Refusing non-visio-native non-empty target: {target}')


def check_parity(source: Path, target: Path, agents_link: Path | None):
    src_files = iter_clean_files(source)
    mismatches = []
    missing = []
    for rel in src_files:
        tgt_file = target / rel
        if not tgt_file.is_file():
            missing.append(rel)
        elif sha256_bytes(source / rel) != sha256_bytes(tgt_file):
            mismatches.append(rel)

    tgt_files = iter_clean_files(target) if target.exists() else []
    src_set = set(src_files)
    extra = [rel for rel in tgt_files if rel not in src_set]
    stale_dirs, stale_files = find_stale_artifacts(target)

    link_status = 'skipped'
    link_ok = True
    if agents_link is not None:
        if not agents_link.exists() and not agents_link.is_symlink():
            link_status = 'missing'
            link_ok = False
        elif not agents_link.is_symlink():
            link_status = 'not_symlink'
            link_ok = False
        elif agents_link.resolve() != target.resolve():
            link_status = f'wrong_target:{agents_link.resolve()}'
            link_ok = False
        else:
            link_status = f'ok->{target}'

    ok = (
        target.is_dir()
        and not mismatches
        and not missing
        and not extra
        and not stale_dirs
        and not stale_files
        and link_ok
    )
    return {
        'ok': ok,
        'source': str(source),
        'target': str(target),
        'files_checked': len(src_files),
        'mismatches': mismatches,
        'missing': missing,
        'extra': extra,
        'stale_dirs': stale_dirs,
        'stale_files': stale_files,
        'agents_link': link_status,
    }


def sync_package(source: Path, target: Path, agents_link: Path | None, backup_dir: Path):
    # 最先执行目标及辅助路径安全性校验，早于任何备份目录创建、删除或写入操作。
    validate_sync_target(source, target)

    src = source.resolve()
    tgt = target.resolve(strict=False)
    backup_resolved = backup_dir.resolve(strict=False)
    if backup_resolved == backup_resolved.parent:
        raise ValueError(f'Refusing root directory as backup_dir: {backup_dir}')
    if (
        backup_resolved == tgt
        or tgt in backup_resolved.parents
        or backup_resolved == src
        or src in backup_resolved.parents
    ):
        raise ValueError(f'Refusing backup_dir overlapping target or source: {backup_dir}')

    if not source.is_dir():
        raise FileNotFoundError(f'Source directory does not exist: {source}')

    if agents_link is not None:
        link_parent = agents_link.parent.resolve(strict=False)
        link_resolved_self = link_parent / agents_link.name
        if (
            link_resolved_self == link_resolved_self.parent
            or link_resolved_self == tgt
            or tgt in link_resolved_self.parents
            or link_resolved_self == src
            or src in link_resolved_self.parents
        ):
            raise ValueError(f'Refusing agents_link overlapping target or source: {agents_link}')
        if agents_link.exists() or agents_link.is_symlink():
            if not agents_link.is_symlink():
                raise ValueError(f'Refusing to overwrite non-symlink directory: {agents_link}')

    backup_path = None
    if target.exists():
        backup_dir.mkdir(parents=True, exist_ok=True)
        stamp = time.strftime('%Y%m%d-%H%M%S')
        backup_path = backup_dir / f'visio-native-{stamp}'
        idx = 1
        while backup_path.exists():
            idx += 1
            backup_path = backup_dir / f'visio-native-{stamp}-{idx}'
        shutil.copytree(target, backup_path, symlinks=True)

    # 仅允许清理 STALE_CACHE_DIRS（__pycache__/bin/obj），绝不进入或删除 .git 与 .venv，且跳过符号链接。
    if target.exists():
        for dirpath, dirnames, _ in os.walk(target, topdown=True, followlinks=False):
            cur = Path(dirpath)
            kept = []
            for dname in sorted(dirnames):
                d = cur / dname
                if dname in PROTECTED_DIRS or d.is_symlink():
                    continue
                if dname in STALE_CACHE_DIRS and d.is_dir():
                    shutil.rmtree(d)
                    continue
                kept.append(dname)
            dirnames[:] = kept

    clean_files = iter_clean_files(source)
    clean_set = set(clean_files)
    if target.exists():
        # 纵深防御：清理多余文件与空目录时同样跳过相对路径含 .git 或 .venv 的条目。
        for existing in list(target.rglob('*')):
            rel_parts = existing.relative_to(target).parts
            if _has_protected_part(rel_parts):
                continue
            if existing.is_file() and not existing.is_symlink():
                rel = existing.relative_to(target).as_posix()
                if rel not in clean_set or existing.suffix == '.pyc' or existing.name in IGNORE_FILES:
                    existing.unlink()
        for existing_dir in sorted((p for p in target.rglob('*') if p.is_dir() and not p.is_symlink()), reverse=True):
            rel_parts = existing_dir.relative_to(target).parts
            if _has_protected_part(rel_parts):
                continue
            if not any(existing_dir.iterdir()):
                existing_dir.rmdir()

    target.mkdir(parents=True, exist_ok=True)
    for rel in clean_files:
        dst = target / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source / rel, dst)

    if agents_link is not None:
        agents_link.parent.mkdir(parents=True, exist_ok=True)
        if agents_link.is_symlink():
            agents_link.unlink()
        os.symlink(target, agents_link)

    report = check_parity(source, target, agents_link)
    report['synced'] = True
    if backup_path is not None:
        report['backup'] = str(backup_path)
    return report


def main():
    default_source = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=default_source)
    parser.add_argument('--target', type=Path, default=Path.home() / '.codex' / 'skills' / 'visio-native')
    parser.add_argument('--agents-link', type=Path, default=Path.home() / '.agents' / 'skills' / 'visio-native')
    parser.add_argument('--no-agents-link', action='store_true')
    parser.add_argument('--backup-dir', type=Path, default=Path(tempfile.gettempdir()) / 'visio-native-backups')
    parser.add_argument('--check', action='store_true', help='Verify parity and cleanliness without writing')
    parser.add_argument('--run-tests', action='store_true', help='Run unittest suite in target after sync/check')
    args = parser.parse_args()

    agents_link = None if args.no_agents_link else args.agents_link
    if args.check:
        report = check_parity(args.source, args.target, agents_link)
    else:
        report = sync_package(args.source, args.target, agents_link, args.backup_dir)

    if args.run_tests and report['ok']:
        test_dir = args.target / 'tests'
        cp = subprocess.run(
            [sys.executable, '-B', '-m', 'unittest', 'discover', '-s', str(test_dir), '-v'],
            capture_output=True,
            text=True,
        )
        report['tests_returncode'] = cp.returncode
        if cp.returncode != 0:
            report['ok'] = False
            report['tests_output'] = (cp.stdout + '\n' + cp.stderr).strip()

    emit(report)
    return 0 if report['ok'] else 2


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, ValueError) as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(1)
