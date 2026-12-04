"""Synthetic restore and publication tests at the point another file can appear."""

import json
import runpy
import shutil
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier
from zipfile import ZipFile

import pytest

from racktool.core import analysis_package, backup, export, service
from racktool.core.backup import list_backups
from racktool.core.storage import cleanup_application_storage, workbook_backup_directory
from racktool.core.sync import plan_device_rename
from racktool.persistence import load_project
from scripts.build_skill_bundle import build
from tests.integration.test_safe_sync import _make_layout


@pytest.fixture
def full_backup_history(tmp_path):
    source, db = tmp_path / "racks.xlsx", tmp_path / "racks.sqlite"
    _make_layout(source)
    project = service.import_project(source, db)
    device = project.devices[0]
    for index in range(3):
        plan = plan_device_rename(project, device.device_id, f"Synthetic {index}")
        result = service.commit_write_plan(source, db, plan)
        assert result.status == "applied", result.errors
        project = result.project
    return source, db, device


@pytest.mark.parametrize("save_fails", [False, True])
def test_restore_oldest_at_retention_limit(full_backup_history, monkeypatch, save_fails):
    source, db, device = full_backup_history
    previous = {path: path.read_bytes() for path in list_backups(source)}
    assert len(previous) == 3
    selected = list(previous)[-1]
    before = source.read_bytes(), db.read_bytes()
    save = service.save_project
    visible_during_restore = []

    def cleanup_then_save(*args):
        cleanup_application_storage()
        visible_during_restore.append({path: path.read_bytes() for path in list_backups(source)})
        if save_fails:
            raise OSError("simulated persistence failure")
        save(*args)

    monkeypatch.setattr(service, "save_project", cleanup_then_save)
    if save_fails:
        with pytest.raises(OSError, match="simulated persistence failure"):
            service.restore_project_backup(source, db, selected)
        assert before == (source.read_bytes(), db.read_bytes())
        assert previous == {path: path.read_bytes() for path in list_backups(source)}
    else:
        restored = service.restore_project_backup(source, db, selected)
        assert source.read_bytes() == previous[selected]
        assert load_project(db) == restored
        assert next(d for d in restored.devices if d.device_id == device.device_id) == device
        retained = list_backups(source)
        assert len(retained) == 3 and selected not in retained
        assert retained[0].read_bytes() == before[0]
        assert set(retained[1:]) == previous.keys() - {selected}
    assert visible_during_restore == [previous]
    assert set(workbook_backup_directory(source).iterdir()) == set(list_backups(source))


@pytest.mark.parametrize("rollback_failure", [None, "workbook", "database", "both"])
def test_restore_backup_publication_failure(full_backup_history, monkeypatch, rollback_failure):
    source, db, _ = full_backup_history
    original = source.read_bytes(), db.read_bytes()
    previous = {path: path.read_bytes() for path in list_backups(source)}
    selected = list(previous)[-1]
    recovery_dir = workbook_backup_directory(source)
    restore = service.restore_backup

    def fail_publish(candidate, destination):
        assert destination.parent == recovery_dir
        assert source.read_bytes() == previous[selected]
        assert load_project(db).workbook_fingerprint == service.sha256_file(source)
        assert cleanup_application_storage() == []
        assert set(list_backups(source)) == previous.keys()
        # Even losing the publication input must leave both recovery images usable.
        candidate.unlink()
        raise OSError("synthetic publication failure")

    def restore_except_injected_failure(path, target, **kwargs):
        if path != selected and target == source and rollback_failure in ("workbook", "both"):
            raise OSError("synthetic workbook rollback failure")
        if target == db and rollback_failure in ("database", "both"):
            raise OSError("synthetic database rollback failure")
        return restore(path, target, **kwargs)

    with monkeypatch.context() as fault:
        fault.setattr(backup, "publish_staged", fail_publish)
        fault.setattr(service, "restore_backup", restore_except_injected_failure)
        if rollback_failure is None:
            with pytest.raises(OSError, match="synthetic publication failure"):
                service.restore_project_backup(source, db, selected)
        else:
            with pytest.raises(RuntimeError) as failure:
                service.restore_project_backup(source, db, selected)
            assert "synthetic publication failure" in str(failure.value)

    assert cleanup_application_storage() == []
    assert previous == {path: path.read_bytes() for path in list_backups(source)}
    if rollback_failure is None:
        assert set(recovery_dir.iterdir()) == previous.keys()
    else:
        staging, = (path for path in recovery_dir.iterdir() if path.is_dir())
        workbook_copy, = staging.glob(f"{source.name}.bak-*")
        database_copy, = staging.glob(f"{db.name}.bak-*")
        for path in (workbook_copy, database_copy):
            assert str(path) in str(failure.value)
        assert (workbook_copy.read_bytes(), database_copy.read_bytes()) == original
        restore(workbook_copy, source)
        restore(database_copy, db, validator=load_project)
    assert (source.read_bytes(), db.read_bytes()) == original


@pytest.mark.parametrize("use_hardlink", [True, False])
def test_published_recovery_backup_survives_lost_acknowledgement(
    full_backup_history, monkeypatch, use_hardlink,
):
    source, db, _ = full_backup_history
    selected = list_backups(source)[-1]
    selected_bytes, before_restore = selected.read_bytes(), source.read_bytes()
    publish = backup.publish_staged

    def publish_then_lose_acknowledgement(staged, destination):
        publish(staged, destination)
        cleanup_application_storage()
        raise OSError("publication acknowledgement lost")

    if not use_hardlink:
        def unsupported_link(*args):
            raise OSError("no hardlinks on this volume")

        monkeypatch.setattr(backup.os, "link", unsupported_link)
    monkeypatch.setattr(backup, "publish_staged", publish_then_lose_acknowledgement)
    result = service.restore_project_backup(source, db, selected)
    assert load_project(db) == result
    assert source.read_bytes() == selected_bytes
    retained = list_backups(source)
    assert len(retained) == 3 and selected not in retained
    assert retained[0].read_bytes() == before_restore
    assert set(workbook_backup_directory(source).iterdir()) == set(retained)


@pytest.mark.parametrize("suffix", ["xlsx", "zip"])
@pytest.mark.parametrize("overwrite", [False, True])
def test_export_target_created_during_validation(tmp_path, monkeypatch, suffix, overwrite):
    source, db = tmp_path / "source.xlsx", tmp_path / "state.sqlite"
    _make_layout(source)
    project = service.import_project(source, db)
    before = source.read_bytes(), db.read_bytes()
    target = tmp_path / f"output.{suffix}"
    if suffix == "xlsx":
        module, validator = export, "_validate_export"
        publish, argument = export.export_project_workbook, project
    else:
        module, validator = analysis_package, "_validate_package"
        publish, argument = analysis_package.export_analysis_package, source
    validate = getattr(module, validator)

    def validate_then_create_target(*args):
        validate(*args)
        with target.open("xb") as stream:
            stream.write(b"independent output")

    monkeypatch.setattr(module, validator, validate_then_create_target)
    if overwrite:
        assert publish(argument, target, overwrite=True) == target
        with ZipFile(target) as archive:
            assert archive.testzip() is None
            assert ("xl/workbook.xml" if suffix == "xlsx" else "manifest.json") in archive.namelist()
    else:
        with pytest.raises(FileExistsError):
            publish(argument, target)
        assert target.read_bytes() == b"independent output"
    assert not list(tmp_path.glob(".output.tmp-*"))
    assert before == (source.read_bytes(), db.read_bytes())


@pytest.fixture(scope="module")
def skill_package(tmp_path_factory) -> Path:
    root = tmp_path_factory.mktemp("portable package")
    with ZipFile(build(root / "bundle.zip", "test.1")) as archive:
        archive.extractall(root / "racktool")
    return root / "racktool"


def test_two_validated_analysis_packages_publish_one_complete_winner(tmp_path, monkeypatch):
    source, target = tmp_path / "source.xlsx", tmp_path / "same.zip"
    _make_layout(source)
    source_bytes = source.read_bytes()
    both_validated = Barrier(2)
    validate = analysis_package._validate_package

    def wait_after_validation(*args):
        validate(*args)
        both_validated.wait(timeout=30)

    monkeypatch.setattr(analysis_package, "_validate_package", wait_after_validation)
    with ThreadPoolExecutor(max_workers=2) as pool:
        attempts = {
            include: pool.submit(analysis_package.export_analysis_package, source, target,
                                 include_source=include)
            for include in (True, False)
        }
    winners = [include for include, future in attempts.items() if future.exception() is None]
    assert len(winners) == 1
    winner = winners[0]
    assert attempts[winner].result() == target
    with pytest.raises(FileExistsError):
        attempts[not winner].result()
    with ZipFile(target) as archive:
        assert archive.testzip() is None
        assert json.loads(archive.read("manifest.json"))["source"]["included"] is winner
        assert ("source.xlsx" in archive.namelist()) == winner
    assert source.read_bytes() == source_bytes
    assert not list(tmp_path.glob(".same.tmp-*"))


@pytest.mark.parametrize("suffix", ["xlsx", "zip"])
def test_default_export_preserves_dangling_destination_link(tmp_path, suffix):
    source = tmp_path / "source.xlsx"
    _make_layout(source)
    target = tmp_path / f"report.{suffix}"
    missing = tmp_path / f"missing.{suffix}"
    try:
        target.symlink_to(missing)
    except OSError as error:
        pytest.skip(f"symlink creation unavailable: {error}")
    with pytest.raises(FileExistsError):
        if suffix == "xlsx":
            project = service.import_project(source, tmp_path / "project.sqlite")
            export.export_project_workbook(project, target)
        else:
            analysis_package.export_analysis_package(source, target)
    assert target.is_symlink() and not missing.exists()


@pytest.mark.parametrize("copy_fault", ["read-error", "incomplete-copy"])
def test_interrupted_install_retries_cleanly(tmp_path, skill_package, monkeypatch, copy_fault):
    main = runpy.run_path(str(skill_package / "install.py"))["main"]
    destination = tmp_path / "skills with spaces" / "racktool"
    monkeypatch.setattr(sys, "argv", ["install.py", "--destination", str(destination)])
    copyfile = shutil.copyfile

    def interrupt(src, dst, **kwargs):
        if copy_fault == "read-error" and Path(src).name == "checksums.json":
            raise OSError("simulated copy interruption")
        copied = copyfile(src, dst, **kwargs)
        if copy_fault == "incomplete-copy" and Path(src).name == "SKILL.md":
            Path(dst).write_text("incomplete", encoding="utf-8")
        return copied

    with monkeypatch.context() as fault:
        fault.setattr(shutil, "copyfile", interrupt)
        with pytest.raises((SystemExit, OSError)):
            main()
    assert list(destination.parent.iterdir()) == []
    assert main() == 0
    assert (destination / "checksums.json").read_bytes() == (skill_package / "checksums.json").read_bytes()
    marker = destination / "local-marker"
    marker.touch()
    with pytest.raises(SystemExit) as duplicate:
        main()
    assert duplicate.value.code == 2 and marker.exists()


def test_install_preserves_concurrent_empty_directory(tmp_path, skill_package, monkeypatch):
    main = runpy.run_path(str(skill_package / "install.py"))["main"]
    destination = tmp_path / "racktool"
    monkeypatch.setattr(sys, "argv", ["install.py", "--destination", str(destination)])
    copytree = shutil.copytree

    def copy_then_create_destination(src, dst, *args, **kwargs):
        copied = copytree(src, dst, *args, **kwargs)
        if Path(src) == skill_package:
            destination.mkdir(exist_ok=True)
        return copied

    monkeypatch.setattr(shutil, "copytree", copy_then_create_destination)
    with pytest.raises(SystemExit) as collision:
        main()
    assert collision.value.code == 2
    assert list(destination.iterdir()) == []
    assert list(tmp_path.iterdir()) == [destination]
