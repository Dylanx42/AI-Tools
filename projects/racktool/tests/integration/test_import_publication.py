"""Exercise import and rescan publication using independent SQLite projects."""

from dataclasses import replace
from unittest.mock import Mock

import pytest

from racktool.core import service
from racktool.core.identity import sha256_file
from racktool.persistence import load_project, save_project
from tests.integration.test_safe_sync import _make_layout


@pytest.fixture
def import_case(tmp_path):
    source = tmp_path / "source.xlsx"
    database = tmp_path / "target.sqlite"
    _make_layout(source)
    project = service.import_workbook(source)
    external = replace(project, metadata={**project.metadata, "writer": "external"})
    return source, database, project, external


def test_source_rejected_before_save_preserves_external_commit(import_case, monkeypatch):
    source, database, original, external = import_case
    save_project(database, original)
    external_bytes = None

    def change_before_source_check(path):
        nonlocal external_bytes
        if path == source and external_bytes is None:
            save_project(database, external)
            external_bytes = database.read_bytes()
            with source.open("ab") as stream:
                stream.write(b"source changed before save")
        return sha256_file(path)

    importer_save = Mock(wraps=save_project)
    monkeypatch.setattr(service, "sha256_file", change_before_source_check)
    monkeypatch.setattr(service, "save_project", importer_save)
    with pytest.raises(ValueError, match="changed before project persistence"):
        service.import_project(source, database)
    importer_save.assert_not_called()
    assert database.read_bytes() == external_bytes
    assert load_project(database).metadata["writer"] == "external"


@pytest.mark.parametrize(("operation", "existing"), [
    (service.import_project, False),
    (service.import_project, True),
    (service.rescan_project, True),
], ids=["import-new", "import-existing", "rescan"])
@pytest.mark.parametrize(
    "failure", ["source-change", "save-error", "readback-error", "destination-change"]
)
def test_external_commit_after_save_survives_rejection(
    import_case, monkeypatch, operation, existing, failure,
):
    source, database, original, external = import_case
    if existing:
        save_project(database, original)
        original_bytes = database.read_bytes()
    external_bytes = None

    def save_then_commit_externally(path, project):
        nonlocal external_bytes
        save_project(path, project)
        if existing:
            assert database.read_bytes() == original_bytes
        else:
            assert not database.exists()
        save_project(database, external)
        external_bytes = database.read_bytes()
        if failure == "save-error":
            raise OSError("injected failure after save")
        if failure == "source-change":
            with source.open("ab") as stream:
                stream.write(b"source changed after save")

    monkeypatch.setattr(service, "save_project", save_then_commit_externally)
    if failure == "readback-error":
        def fail_readback(path):
            persisted = load_project(path)
            if external_bytes is None:
                return persisted
            raise ValueError("injected readback failure")

        monkeypatch.setattr(service, "load_project", fail_readback)
        rejection = pytest.raises(ValueError, match="injected readback failure")
    elif failure == "save-error":
        rejection = pytest.raises(OSError, match="injected failure after save")
    elif failure == "source-change":
        rejection = pytest.raises(ValueError, match="source changed")
    elif existing:
        rejection = pytest.raises(ValueError, match="database changed")
    else:
        rejection = pytest.raises(FileExistsError)
    with rejection:
        operation(source, database)
    assert database.read_bytes() == external_bytes
    assert load_project(database).metadata["writer"] == "external"
    assert set(source.parent.iterdir()) == {source, database}


def test_external_commit_during_rescan_read_survives_publication(import_case, monkeypatch):
    source, database, original, external = import_case
    save_project(database, original)
    external_bytes = None

    def change_after_read(path):
        nonlocal external_bytes
        persisted = load_project(path)
        if path == database and external_bytes is None:
            save_project(database, external)
            external_bytes = database.read_bytes()
        return persisted

    monkeypatch.setattr(service, "load_project", change_after_read)
    with pytest.raises(ValueError, match="database changed"):
        service.rescan_project(source, database)
    assert database.read_bytes() == external_bytes
    assert load_project(database).metadata["writer"] == "external"


def test_new_database_appears_at_publication(import_case, monkeypatch):
    source, database, _, external = import_case
    publish = service.publish_staged
    external_bytes = None

    def create_then_publish(candidate, destination, *, overwrite):
        nonlocal external_bytes
        save_project(database, external)
        external_bytes = database.read_bytes()
        publish(candidate, destination, overwrite=overwrite)

    monkeypatch.setattr(service, "publish_staged", create_then_publish)
    with pytest.raises(FileExistsError):
        service.import_project(source, database)
    assert database.read_bytes() == external_bytes
    assert load_project(database).metadata["writer"] == "external"


def test_reimport_can_replace_unchanged_database(import_case):
    source, database, _, external = import_case
    save_project(database, external)
    imported = service.import_project(source, database)
    assert load_project(database) == imported
    assert imported.project_id != external.project_id
    assert "writer" not in imported.metadata
