"""SQLite payload boundaries on the normal read-only query path."""

from __future__ import annotations

import json
import sqlite3
from contextlib import closing
from pathlib import Path

import pytest

from racktool.cli.main import main
from racktool.core.identity import sha256_file
from racktool.core.service import load_project_state
from tests.integration.test_query_scale import _database


def _replace_first_device(database: Path, raw: str | bytes) -> None:
    with closing(sqlite3.connect(database)) as connection:
        connection.execute("UPDATE devices SET payload_json = ? WHERE device_id = 'A01-00'", (raw,))
        connection.commit()


@pytest.mark.parametrize("encoding", ["trailing-space", "padded-text", "utf-8-sig", "utf-16"])
def test_legacy_payloads_load_with_same_defaults_and_order(tmp_path: Path, encoding: str) -> None:
    database = tmp_path / "legacy.sqlite"
    _database(database, 2)
    expected = load_project_state(database)
    device = expected.devices[0]
    raw = json.dumps({"device_id": device.device_id, "display_text": device.display_text},
                     ensure_ascii=False)
    if encoding == "padded-text":
        _replace_first_device(database, f"\t {raw}\r\n")
    elif encoding == "trailing-space":
        _replace_first_device(database, raw + "\n")
    else:
        _replace_first_device(database, raw.encode(encoding))
    before = sha256_file(database)
    assert load_project_state(database) == expected
    assert sha256_file(database) == before


@pytest.mark.parametrize("suffix", ["{}", "  []", ",", "\x00"])
def test_restore_rejects_extra_json_after_valid_object(tmp_path: Path, suffix: str) -> None:
    database = tmp_path / "extra.sqlite"
    _database(database, 1)
    raw = '{"device_id":"A01-00","display_text":"synthetic"}'
    _replace_first_device(database, raw + suffix)
    with pytest.raises(json.JSONDecodeError, match="Extra data") as error:
        load_project_state(database)
    assert error.value.pos == len(raw) + len(suffix) - len(suffix.lstrip())


@pytest.mark.parametrize("raw", ["[]", "null", "42"])
def test_restore_requires_a_json_object(tmp_path: Path, raw: str) -> None:
    database = tmp_path / "shape.sqlite"
    _database(database, 1)
    _replace_first_device(database, raw)
    with pytest.raises(TypeError, match="Persisted payload must be an object"):
        load_project_state(database)


@pytest.mark.parametrize(("table", "key", "reference"), [
    ("placements", "placement_id", "rack_id"),
    ("placements", "placement_id", "device_id"),
    ("mappings", "mapping_id", "rack_id"),
    ("mappings", "mapping_id", "device_id"),
])
def test_restore_checks_references_outside_requested_page(
    tmp_path: Path, table: str, key: str, reference: str, capsys: pytest.CaptureFixture[str],
) -> None:
    database = tmp_path / "references.sqlite"
    _database(database, 2)
    # This device and its mapping belong to the last cabinet of the project.
    row_id = "B02-15" if table == "placements" else "map-B02-15"
    with closing(sqlite3.connect(database)) as connection:
        raw, = connection.execute(
            f"SELECT payload_json FROM {table} WHERE {key} = ?", (row_id,)
        ).fetchone()
        payload = {**json.loads(raw), reference: "absent"}
        connection.execute(f"UPDATE {table} SET payload_json = ? WHERE {key} = ?",
                           (json.dumps(payload), row_id))
        connection.commit()
    request = tmp_path / "first-rack.json"
    request.write_text('{"kind":"free","limit":1}', encoding="utf-8")
    assert main(["conversation", "query", str(database), "--request", str(request)]) == 2
    rejected = json.loads(capsys.readouterr().out)
    assert rejected["status"] == "rejected" and "dangling" in rejected["message"]
