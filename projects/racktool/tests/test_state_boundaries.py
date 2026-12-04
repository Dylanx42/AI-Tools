"""State boundaries exercised only with workbooks and projects created in tmp_path."""

import sqlite3
from contextlib import closing
from pathlib import Path

import pytest
from openpyxl import load_workbook
from openpyxl.workbook.defined_name import DefinedName

from racktool.core import add_draft_device, create_draft_project, export_project_workbook
from racktool.core.backup import create_backup, restore_backup
from racktool.core.position_table import apply_position_table, preview_position_table
from racktool.core.service import commit_write_plan, import_project
from racktool.core.sync import plan_device_move
from racktool.persistence import load_project
from tests.integration.test_bound_device_edits import _setup
from tests.integration.test_safe_sync import _make_layout


def _edit_position(path: Path, new_name: str | None = None) -> None:
    workbook = load_workbook(path)
    try:
        sheet = workbook["设备位置表"]
        sheet["D2"] = "2-3U"
        if new_name is not None:
            sheet["B2"] = new_name
            sheet["B2"].data_type = "s"
        workbook.save(path)
    finally:
        workbook.close()


@pytest.mark.parametrize("new_name", [None, "=a literal label"])
def test_bound_table_move_preserves_formula_until_renamed(tmp_path: Path, new_name: str | None):
    formula = "=SUM(1,2)"
    source, database, project, device, _, _ = _setup(tmp_path, text=formula)
    original = source.read_bytes()
    table = export_project_workbook(project, tmp_path / "positions.xlsx")
    _edit_position(table, new_name)
    preview = preview_position_table(database, table)
    assert preview.accepted and len(preview.changes) == 1
    result = apply_position_table(database, table, expected_preview_token=preview.preview_token)
    assert result.status == "applied", result.message
    assert result.backup_path and Path(result.backup_path).read_bytes() == original
    saved = load_project(database)
    assert saved.devices[0].device_id == device.device_id
    mapping = next(item for item in saved.mappings if item.device_id == device.device_id)
    assert mapping.source_range == "B11:B12"
    workbook = load_workbook(source, data_only=False)
    try:
        cell = workbook[mapping.sheet_name]["B11"]
        assert (cell.value, cell.data_type) == ((new_name, "s") if new_name else (formula, "f"))
        assert workbook[mapping.sheet_name]["B4"].value is None
    finally:
        workbook.close()


def test_draft_table_move_preserves_original_line_endings(tmp_path: Path):
    database = tmp_path / "draft.sqlite"
    create_draft_project(database, count=1, height_u=12)
    name = "Synthetic\r\nlabel"
    project = add_draft_device(database, "A01", 9, 10, name)
    table = export_project_workbook(project, tmp_path / "positions.xlsx")
    original = database.read_bytes()
    _edit_position(table)
    preview = preview_position_table(database, table)
    assert preview.accepted and len(preview.changes) == 1
    result = apply_position_table(database, table, expected_preview_token=preview.preview_token)
    assert result.status == "applied"
    assert result.backup_path and Path(result.backup_path).read_bytes() == original
    saved = load_project(database)
    assert saved.devices == project.devices
    assert (saved.placements[0].start_u, saved.placements[0].end_u) == (2, 3)


@pytest.mark.parametrize(("owner", "reference", "protected"), [
    ("无关表", "'Row A'!$B$8:$B$9", True),
    ("workbook", "'row a'!$B$8:$B$9", True),
    ("workbook", "'Lab''s'!$B$2", True),
    ("无关表", "$F$1,'Row A'!$B$8:$B$9", True),
    ("无关表", "$B$8:$B$9", False),
])
def test_move_resolves_named_range_against_its_destination_sheet(
    tmp_path: Path, owner: str, reference: str, protected: bool,
):
    source, database = tmp_path / "racks.xlsx", tmp_path / "racks.sqlite"
    _make_layout(source)
    workbook = load_workbook(source)
    try:
        workbook["机柜"].title = "Lab's" if "Lab''s" in reference else "Row A"
        container = workbook if owner == "workbook" else workbook[owner]
        container.defined_names.add(DefinedName("ReservedCells", attr_text=reference))
        workbook.save(source)
    finally:
        workbook.close()
    project = import_project(source, database)
    device = next(item for item in project.devices if item.display_text == "设备 A")
    original_files = source.read_bytes(), database.read_bytes()
    plan = plan_device_move(project, device.device_id, project.racks[0].rack_id, 5, 6)
    result = commit_write_plan(source, database, plan)
    if protected:
        assert any(item.code == "unsupported-defined-name" for item in plan.conflicts)
        assert result.status == "rejected" and result.backup_path is None
        assert original_files == (source.read_bytes(), database.read_bytes())
    else:
        assert result.status == "applied", result.errors


@pytest.mark.parametrize(("table", "key"), [
    ("racks", "rack_id"), ("devices", "device_id"),
    ("placements", "placement_id"), ("mappings", "mapping_id"),
])
def test_restore_rejects_database_with_inconsistent_entity_identity(
    tmp_path: Path, table: str, key: str,
):
    database = tmp_path / "draft.sqlite"
    create_draft_project(database, count=1, height_u=12)
    project = add_draft_device(database, "A01", 1, 1, "Synthetic device")
    original = database.read_bytes()
    backup = create_backup(database, kind="transaction")
    # Model an inconsistent backup record, keeping its serialized entity and project valid.
    with closing(sqlite3.connect(backup)) as connection:
        connection.execute(f"UPDATE {table} SET {key} = 'different-' || {key}")
        connection.commit()
    with pytest.raises(ValueError, match=key):
        restore_backup(backup, database, validator=load_project)
    assert database.read_bytes() == original
    assert load_project(database) == project
