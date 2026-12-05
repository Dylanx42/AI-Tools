#!/usr/bin/env python3
"""Install, sync, clean stale caches, and verify visio-native skill parity. Stdlib only."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

IGNORE_DIRS = {'__pycache__', 'bin', 'obj', '.git', '.venv'}
IGNORE_FILES = {'.DS_Store'}


def emit(value):
    print(json.dumps(value, ensure_ascii=False, separators=(',', ':')))


def iter_clean_files(root: Path):
    files = []
    for path in root.rglob('*'):
        if not path.is_file():
            continue
        rel_parts = path.relative_to(root).parts
        if any(part in IGNORE_DIRS for part in rel_parts):
            continue
        if path.name in IGNORE_FILES or path.suffix == '.pyc':
            continue
        files.append(path.relative_to(root).as_posix())
    return sorted(files)


def sha256_bytes(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def find_stale_artifacts(root: Path):
    stale_dirs = []
    stale_files = []
    if not root.exists():
        return stale_dirs, stale_files
    for path in sorted(root.rglob('*')):
        rel = path.relative_to(root).as_posix()
        if path.is_dir() and path.name in IGNORE_DIRS:
            stale_dirs.append(rel)
        elif path.is_file() and (path.suffix == '.pyc' or path.name in IGNORE_FILES):
            stale_files.append(rel)
    return stale_dirs, stale_files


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
    if not source.is_dir():
        raise FileNotFoundError(f'Source directory does not exist: {source}')
    if target.exists() and source.resolve() == target.resolve():
        raise ValueError('Source and target resolve to the same directory')

    if agents_link is not None and (agents_link.exists() or agents_link.is_symlink()):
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

    # Remove stale cache directories and extra files before/during sync.
    for stale_name in IGNORE_DIRS:
        if target.exists():
            for d in sorted(target.rglob(stale_name), reverse=True):
                if d.is_dir():
                    shutil.rmtree(d)

    clean_files = iter_clean_files(source)
    clean_set = set(clean_files)
    if target.exists():
        for existing in list(target.rglob('*')):
            if existing.is_file():
                rel = existing.relative_to(target).as_posix()
                if rel not in clean_set or existing.suffix == '.pyc' or existing.name in IGNORE_FILES:
                    existing.unlink()
        for existing_dir in sorted((p for p in target.rglob('*') if p.is_dir()), reverse=True):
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
