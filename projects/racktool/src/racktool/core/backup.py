from __future__ import annotations

import os
import shutil
import stat
from collections.abc import Callable
from datetime import UTC, datetime
from pathlib import Path
from typing import Literal

from racktool.core.identity import normalize_path, sha256_file, unique_suffix
from racktool.core.ooxml import load_xlsx_workbook
from racktool.core.storage import (
    prune_workbook_backups,
    transaction_backup_directory,
    workbook_backup_directory,
)
from racktool.persistence.publication import publish_staged


def rotate_recovery_backups(source: Path) -> None:
    try:
        prune_workbook_backups(source)
    except OSError:
        pass  # Managed-storage cleanup will retry.


def copy_backup_to(source: Path, directory: Path, *, verify: bool = False) -> Path:
    source_path = normalize_path(source)
    if not source_path.is_file():
        raise FileNotFoundError(source_path)
    directory.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(UTC).strftime("%Y%m%dT%H%M%S%fZ")
    backup_path = directory / (
        f"{source_path.name}.bak-{stamp}-{unique_suffix()}"
    )
    try:
        shutil.copy2(source_path, backup_path)
        backup_path.touch()
        if verify and sha256_file(backup_path) != sha256_file(source_path):
            raise OSError(f"Backup verification failed for {source_path}")
    except OSError:
        backup_path.unlink(missing_ok=True)
        raise
    return backup_path


def create_backup(source: Path, *, kind: Literal["recovery", "transaction"] = "recovery") -> Path:
    directory = (
        workbook_backup_directory(source) if kind == "recovery" else transaction_backup_directory(source)
    )
    backup_path = copy_backup_to(source, directory)
    if kind == "recovery":
        rotate_recovery_backups(source)
    return backup_path


def publish_recovery_backup(staged: Path, recovery_directory: Path) -> None:
    # Hand off a separate directory entry. The original remains available for
    # rollback even if publication fails after consuming its input.
    candidate = staged.parent / "publish.tmp"
    try:
        os.link(staged, candidate)
    except OSError:
        shutil.copy2(staged, candidate)
        if sha256_file(candidate) != sha256_file(staged):
            raise OSError("Recovery backup publication copy failed verification")
    destination = recovery_directory / staged.name
    prepared = candidate.stat()
    try:
        publish_staged(candidate, destination)
    except OSError:
        # A rename can have taken effect before a filesystem reports an I/O
        # error. Once visible, retention can already have rotated the history.
        try:
            visible = destination.lstat()
            if prepared.st_ino and visible.st_ino:
                published_here = os.path.samestat(prepared, visible)
            else:
                published_here = not candidate.exists()
            committed = (
                published_here and stat.S_ISREG(visible.st_mode)
                and sha256_file(destination) == sha256_file(staged)
            )
        except OSError:
            committed = False
        if not committed:
            raise


def create_temp_copy(source: Path) -> Path:
    source_path = normalize_path(source)
    stamp = datetime.now(UTC).strftime("%Y%m%dT%H%M%S%fZ")
    temp_path = source_path.with_name(
        f".{source_path.stem}.tmp-{stamp}-{unique_suffix()}{source_path.suffix}"
    )
    shutil.copy2(source_path, temp_path)
    return temp_path


def list_backups(source: Path) -> list[Path]:
    source_path = normalize_path(source)
    central = workbook_backup_directory(source_path).glob(f"{source_path.name}.bak-*")
    legacy = source_path.parent.glob(f"{source_path.name}.bak-*")
    return sorted(
        {
            item
            for item in (*central, *legacy)
            if item.is_file() and not item.is_symlink()
        },
        key=lambda item: (item.stat().st_mtime_ns, item.name),
        reverse=True,
    )


def discard_backup(backup: Path) -> bool:
    backup_path = normalize_path(backup)
    try:
        if not backup_path.is_file() or backup_path.is_symlink():
            return False
        backup_path.unlink()
    except OSError:
        return False
    return True


def _reload_xlsx(path: Path) -> None:
    workbook = load_xlsx_workbook(path)
    workbook.close()


def restore_backup(
    backup: Path,
    source: Path,
    *,
    validator: Callable[[Path], None] | None = None,
) -> Path:
    backup_path = normalize_path(backup)
    source_path = normalize_path(source)
    if not backup_path.is_file():
        raise FileNotFoundError(backup_path)
    if backup_path.name.startswith(f"{source_path.name}.bak-") is False:
        raise ValueError("Backup file does not belong to the source workbook")
    source_fingerprint = sha256_file(source_path)
    temp_path = create_temp_copy(source_path)
    try:
        shutil.copy2(backup_path, temp_path)
        if source_path.suffix.lower() == ".xlsx":
            _reload_xlsx(temp_path)
        if validator is not None:
            validator(temp_path)
        if sha256_file(source_path) != source_fingerprint:
            raise ValueError("Source changed while the backup was being validated")
        temp_path.replace(source_path)
    except Exception:
        if temp_path.exists():
            temp_path.unlink()
        raise
    return source_path
