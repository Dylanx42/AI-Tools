from __future__ import annotations

import os
import shutil
from dataclasses import replace
from pathlib import Path
from stat import S_ISREG
from tempfile import TemporaryDirectory

from racktool.core.backup import create_backup, discard_backup, restore_backup
from racktool.core.identity import normalize_path, sha256_file, unique_suffix
from racktool.core.project import (
    _rescan_snapshot,
    import_workbook,
    project_error_conflicts,
    rescan_workbook,
)
from racktool.core.storage import (
    cleanup_application_storage,
    default_project_database_path,
    discard_legacy_transaction_backups,
    legacy_database_path,
    migrate_legacy_workbook_backups,
)
from racktool.core.sync import WritePlan, WriteResult, apply_writeback
from racktool.models.project import RackProject, RescanResult
from racktool.persistence import load_project, save_project
from racktool.persistence.publication import publish_staged
from racktool.profiles.schema import LayoutProfile


def _validate_database(path: Path) -> None:
    load_project(path)


def _restore_database(backup: Path | None, database: Path) -> None:
    if backup is not None:
        restore_backup(backup, database, validator=_validate_database)


def _discard(backup: Path | None) -> None:
    if backup is not None:
        discard_backup(backup)


def prepare_default_project_database(workbook: Path) -> tuple[Path, str | None]:
    source = normalize_path(workbook)
    try:
        cleanup_application_storage()
    except OSError:
        pass
    try:
        migrated_workbook_backups = migrate_legacy_workbook_backups(source)
    except OSError:
        migrated_workbook_backups = []
    target = default_project_database_path(source)
    legacy = legacy_database_path(source)
    message: str | None = None
    if migrated_workbook_backups:
        message = "已整理旧版 Excel 备份"
    if not legacy.is_file() or legacy.is_symlink():
        return target, message

    if target.is_file():
        try:
            current = load_project(target)
            previous = load_project(legacy)
        except Exception:  # noqa: BLE001
            return target, message
        if current.to_dict() != previous.to_dict():
            raise ValueError(
                "发现两份内容不同的项目数据，RackTool 为避免覆盖已停止自动整理。"
            )
        try:
            legacy.unlink()
        except OSError:
            return target, "已使用 RackTool 专用目录；旧版项目文件将在下次继续清理"
        try:
            discard_legacy_transaction_backups(legacy)
        except OSError:
            return target, "已清理旧版项目文件；旧事务备份将在下次继续清理"
        return target, "已清理重复的旧版项目文件"

    previous = load_project(legacy)
    if previous.source_workbook is None:
        raise ValueError("旧版项目文件没有记录对应的 Excel，无法安全迁移。")
    if normalize_path(Path(previous.source_workbook)) != source:
        raise ValueError("旧版项目文件与当前 Excel 不匹配，无法安全迁移。")
    target.parent.mkdir(parents=True, exist_ok=True)
    temporary = target.with_name(f".{target.name}.migrating-{unique_suffix()}")
    target_created = False
    try:
        shutil.copy2(legacy, temporary)
        if sha256_file(temporary) != sha256_file(legacy):
            raise OSError("项目数据迁移校验失败")
        migrated = load_project(temporary)
        if migrated.to_dict() != previous.to_dict():
            raise ValueError("项目数据迁移后内容不一致")
        os.replace(temporary, target)
        target_created = True
        if load_project(target).to_dict() != previous.to_dict():
            raise ValueError("项目数据迁移后重新打开校验失败")
    except Exception:
        if temporary.exists():
            temporary.unlink()
        if target_created and target.exists():
            target.unlink()
        raise
    try:
        legacy.unlink()
    except OSError:
        return target, "已迁入 RackTool 专用目录；旧版项目文件将在下次继续清理"
    try:
        discard_legacy_transaction_backups(legacy)
    except OSError:
        return target, "已迁入 RackTool 专用目录；旧事务备份将在下次继续清理"
    return target, "已把旧版项目数据移到 RackTool 专用目录"


def _validated_rescan(
    snapshot: Path,
    source: Path,
    project: RackProject,
) -> RackProject:
    result = _rescan_snapshot(snapshot, source, project)
    if not result.accepted:
        raise ValueError("; ".join(item.message for item in result.conflicts))
    errors = [item for item in result.project.conflicts if item.severity == "error"]
    if errors:
        raise ValueError("; ".join(item.message for item in errors))
    return result.project


def load_project_state(database: Path) -> RackProject:
    return load_project(normalize_path(database))


def _database_revision(database: Path) -> tuple[os.stat_result, str] | None:
    try:
        info = database.lstat()
    except FileNotFoundError:
        return None
    if not S_ISREG(info.st_mode):
        raise ValueError("The project database must be a regular file")
    return info, sha256_file(database)


def _publish_bound_project(
    project: RackProject,
    source: Path,
    database: Path,
    revision: tuple[os.stat_result, str] | None,
    *,
    source_changed_message: str,
) -> RackProject:
    database.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix=".racktool-project-", dir=database.parent) as staging:
        candidate = Path(staging) / "project.sqlite"
        save_project(candidate, project)
        persisted = load_project(candidate)
        digest = sha256_file(database) if revision is not None else None
        if sha256_file(source) != persisted.workbook_fingerprint:
            raise ValueError(source_changed_message)
        if revision is not None:
            previous, previous_digest = revision
            current = database.lstat()
            if (
                digest != previous_digest
                or not os.path.samestat(previous, current)
                or previous.st_size != current.st_size
                or previous.st_mtime_ns != current.st_mtime_ns
                or previous.st_ctime_ns != current.st_ctime_ns
            ):
                raise ValueError("The project database changed during persistence")
        # All checks precede publication. A rejected candidate owns only its staging directory.
        publish_staged(candidate, database, overwrite=revision is not None)
        return persisted


def import_project(
    workbook: Path,
    database: Path,
    *,
    profile: LayoutProfile | None = None,
    expected_sha256: str | None = None,
) -> RackProject:
    source = normalize_path(workbook)
    database_path = normalize_path(database)
    if source == database_path:
        raise ValueError("The project database must not overwrite the source workbook")
    if expected_sha256 is not None and (
        len(expected_sha256) != 64 or any(c not in "0123456789abcdef" for c in expected_sha256)
    ):
        raise ValueError("expected_sha256 must be a lowercase SHA256 digest")
    revision = _database_revision(database_path)
    if expected_sha256 is not None and sha256_file(source) != expected_sha256:
        raise ValueError("Source SHA256 no longer matches the reviewed layout; analyze again")
    project = import_workbook(source, profile=profile)
    fingerprint = project.workbook_fingerprint
    if expected_sha256 is not None and fingerprint != expected_sha256:
        raise ValueError("The import snapshot no longer matches the reviewed SHA256")
    errors = project_error_conflicts(project)
    if errors:
        raise ValueError("; ".join(item.message for item in errors))
    if sha256_file(source) != fingerprint:
        raise ValueError("The source changed before project persistence")
    return _publish_bound_project(
        project, source, database_path, revision,
        source_changed_message="The source changed during project persistence",
    )


def rescan_project(workbook: Path, database: Path) -> RescanResult:
    source = normalize_path(workbook)
    database_path = normalize_path(database)
    revision = _database_revision(database_path)
    if revision is None:
        raise FileNotFoundError(database_path)
    current = load_project(database_path)
    result = rescan_workbook(source, current)
    if not result.accepted:
        return result
    if sha256_file(source) != result.project.workbook_fingerprint:
        raise ValueError("The source changed before persisting the rescan")
    persisted = _publish_bound_project(
        result.project, source, database_path, revision,
        source_changed_message="The source changed while persisting the rescan",
    )
    return replace(result, project=persisted)


def commit_write_plan(
    workbook: Path,
    database: Path,
    plan: WritePlan,
) -> WriteResult:
    source = normalize_path(workbook)
    database_path = normalize_path(database)
    current = load_project(database_path)
    if not plan.actions:
        return apply_writeback(source, current, plan)
    database_backup = create_backup(database_path, kind="transaction")
    result = apply_writeback(source, current, plan)
    if result.status != "applied" or result.project is None:
        _discard(database_backup)
        return result
    if not result.plan.actions:
        _discard(database_backup)
        return replace(result, project=current)
    try:
        save_project(database_path, result.project)
        persisted = load_project(database_path)
    except Exception as error:  # noqa: BLE001
        rollback_errors: list[str] = []
        database_restored = False
        workbook_restored = False
        try:
            _restore_database(database_backup, database_path)
            database_restored = True
        except Exception as rollback_error:  # noqa: BLE001
            rollback_errors.append(f"database rollback failed: {rollback_error}")
        if result.backup_path is not None:
            try:
                def validate_workbook_rollback(path: Path) -> None:
                    _validated_rescan(path, source, current)

                restore_backup(
                    Path(result.backup_path),
                    source,
                    validator=validate_workbook_rollback,
                )
                workbook_restored = True
            except Exception as rollback_error:  # noqa: BLE001
                rollback_errors.append(f"workbook rollback failed: {rollback_error}")
        if database_restored:
            _discard(database_backup)
        if workbook_restored and result.backup_path is not None:
            _discard(Path(result.backup_path))
        return WriteResult(
            status="failed",
            plan=result.plan,
            backup_path=None if workbook_restored else result.backup_path,
            output_path=str(source),
            project=current,
            message="Project persistence failed; workbook and database rollback was attempted",
            errors=(str(error), *rollback_errors),
        )
    _discard(database_backup)
    return replace(result, project=persisted)


def restore_project_backup(
    workbook: Path,
    database: Path,
    backup: Path,
) -> RackProject:
    from tempfile import mkdtemp

    from racktool.core.backup import (
        copy_backup_to,
        publish_recovery_backup,
        rotate_recovery_backups,
    )
    from racktool.core.storage import workbook_backup_directory

    source = normalize_path(workbook)
    database_path = normalize_path(database)
    current = load_project(database_path)
    errors = project_error_conflicts(current)
    if errors:
        raise ValueError("; ".join(item.message for item in errors))
    # Retention scans files directly under backups/. A private subdirectory on
    # the same filesystem keeps both rollback images outside all cleanup scans.
    recovery_directory = workbook_backup_directory(source)
    recovery_directory.mkdir(parents=True, exist_ok=True)
    staging = Path(mkdtemp(prefix=".restore-", dir=recovery_directory))
    workbook_rollback: Path | None = None
    restored_project: RackProject | None = None

    def validate_restore(candidate: Path) -> None:
        nonlocal restored_project, workbook_rollback
        restored_project = _validated_rescan(candidate, source, current)
        workbook_rollback = copy_backup_to(source, staging, verify=True)

    try:
        database_rollback = copy_backup_to(database_path, staging, verify=True)
        restore_backup(backup, source, validator=validate_restore)
    except Exception:
        shutil.rmtree(staging, ignore_errors=True)
        raise
    if restored_project is None or workbook_rollback is None:
        raise RuntimeError(f"Backup validation did not produce a project state; recovery files: {staging}")
    try:
        save_project(database_path, restored_project)
        persisted = load_project(database_path)
        publish_recovery_backup(workbook_rollback, recovery_directory)
    except Exception as error:
        rollback_errors: list[str] = []
        try:
            _restore_database(database_rollback, database_path)
        except Exception as rollback_error:  # noqa: BLE001
            rollback_errors.append(f"database rollback failed: {rollback_error}")
        try:
            def validate_workbook_rollback(path: Path) -> None:
                _validated_rescan(path, source, current)

            restore_backup(
                workbook_rollback,
                source,
                validator=validate_workbook_rollback,
            )
        except Exception as rollback_error:  # noqa: BLE001
            rollback_errors.append(f"workbook rollback failed: {rollback_error}")
        if rollback_errors:
            raise RuntimeError(
                f"Restore failed: {error}. {'; '.join(rollback_errors)}. "
                f"Retained workbook: {workbook_rollback}. Retained database: {database_rollback}"
            ) from error
        shutil.rmtree(staging, ignore_errors=True)
        raise
    shutil.rmtree(staging, ignore_errors=True)
    rotate_recovery_backups(source)
    return persisted
