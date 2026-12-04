"""Synthetic SQLite query regressions. Run this module directly for the timing benchmark."""

from __future__ import annotations

import gc
from collections.abc import Iterator
from dataclasses import replace
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter

import pytest
from openpyxl.utils import get_column_letter

from racktool.core import conversation
from racktool.core.identity import sha256_file
from racktool.core.project import validate_project
from racktool.core.query import query_project, unique_device
from racktool.core.service import load_project_state
from racktool.core.templates import create_empty_rack_project
from racktool.models.domain import Device, Placement
from racktool.models.project import RackProject, SourceMapping
from racktool.persistence import save_project


def _database(path: Path, count: int) -> None:
    project = create_empty_rack_project(count=count, height_u=48)
    devices = []
    placements = []
    mappings = list(project.mappings)
    for rack in project.racks:
        column = get_column_letter(rack.device_columns[0])
        for index in range(16):
            key = f"{rack.rack_name}-{index:02d}"
            low = 3 * index + 1
            high = low + 1
            devices.append(Device(key, f"Straße {index:02d}"))
            placements.append(Placement(key, key, rack.rack_id, high, low))
            mappings.append(SourceMapping(
                f"map-{key}", project.workbook_fingerprint or "", rack.source_sheet or "",
                f"{column}{rack.u_to_row[high]}:{column}{rack.u_to_row[low]}",
                "device", device_id=key, rack_id=rack.rack_id,
            ))
    # Saving in reverse order exercises the ordering supplied by SQLite on reopen.
    save_project(path, replace(project, devices=devices[::-1], placements=placements[::-1],
                               mappings=mappings))


@pytest.mark.parametrize("kind", [[], {}], ids=["array", "object"])
def test_query_rejects_non_string_kind_with_domain_error(kind: object) -> None:
    project = create_empty_rack_project(count=1)
    with pytest.raises(ValueError, match="kind 只支持 devices、racks、free"):
        query_project(project, {"kind": kind})


def test_reopened_pages_preserve_selector_order_totals_and_identity(tmp_path: Path) -> None:
    database = tmp_path / "synthetic.sqlite"
    _database(database, 2)
    before = sha256_file(database)
    project = load_project_state(database)
    selector = {"contains": "STRASSE", "start_u": 5, "end_u": 4}
    page = query_project(project, {"selector": selector, "offset": 1, "limit": 2})
    assert (page["total"], page["next_offset"]) == (4, 3)
    assert [row["device_id"] for row in page["rows"]] == ["A02-01", "B01-01"]
    assert unique_device(project, {**selector, "room": "两排空机柜", "rack": "b01",
                                   "device": "STRASSE 01", "device_id": "b01-01",
                                   "rack_id": "EMPTY-b01"}) == page["rows"][1]
    with pytest.raises(ValueError, match="4 个候选"):
        unique_device(project, selector)
    assert sha256_file(database) == before


def test_free_page_only_scans_placements_once(tmp_path: Path) -> None:
    database = tmp_path / "synthetic.sqlite"
    _database(database, 4)
    restored = load_project_state(database)

    class CountedPlacements(list[Placement]):
        scans = 0

        def __iter__(self) -> Iterator[Placement]:
            self.scans += 1
            return super().__iter__()

    placements = CountedPlacements(restored.placements)
    project = replace(restored, placements=placements)
    page = query_project(project, {"kind": "free", "offset": 4, "limit": 1})
    assert (page["total"], page["next_offset"]) == (8, 5)
    assert page["rows"][0]["rack"] == "B01"
    assert page["rows"][0]["free_u"] == 16
    assert page["rows"][0]["free_ranges"] == [
        {"start_u": u, "end_u": u, "height_u": 1} for u in range(3, 49, 3)
    ]
    assert placements.scans == 1
    empty = query_project(project, {"kind": "free", "offset": 8})
    assert (empty["rows"], empty["total"], empty["next_offset"]) == ([], 8, None)
    assert placements.scans == 1


def test_free_uses_mapped_units_and_active_placements(tmp_path: Path) -> None:
    database = tmp_path / "sparse.sqlite"
    project = create_empty_rack_project(count=1, height_u=12)
    first, second = project.racks
    sparse = replace(first, u_to_row={u: 20 - u for u in [1, 2, 4, 5, 6, 8, 9, 10, 12]})
    devices = [Device(str(i), "same name") for i in range(4)]
    placements = [
        Placement("0", "0", sparse.rack_id, 6, 4),
        Placement("1", "1", sparse.rack_id, 5, 5),
        Placement("2", "2", sparse.rack_id, 10, 12, status="missing"),
        Placement("3", "3", second.rack_id, 1, 2),
    ]
    save_project(database, replace(project, racks=[sparse, replace(second, status="missing")],
                                   devices=devices, placements=placements))
    restored = load_project_state(database)
    free = query_project(restored, {"kind": "free"})
    assert free["total"] == 1
    assert free["rows"][0]["free_ranges"] == [
        {"start_u": 1, "end_u": 2, "height_u": 2},
        {"start_u": 8, "end_u": 10, "height_u": 3},
        {"start_u": 12, "end_u": 12, "height_u": 1},
    ]
    assert free["rows"][0]["free_u"] == 6
    devices_page = query_project(restored, {"kind": "devices"})
    assert [row["device_id"] for row in devices_page["rows"]] == ["0", "1"]


def test_device_page_only_formats_returned_rows(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    database = tmp_path / "synthetic.sqlite"
    _database(database, 2)
    project = load_project_state(database)
    heights = []
    height_u = Placement.height_u

    def record_height(placement: Placement) -> int:
        heights.append(placement.device_id)
        return height_u.__get__(placement)

    monkeypatch.setattr(Placement, "height_u", property(record_height))
    page = query_project(project, {"kind": "devices", "limit": 2, "offset": 15})
    assert page["total"] == 64
    assert [row["device_id"] for row in page["rows"]] == ["A01-15", "A02-00"]
    assert heights == ["A01-15", "A02-00"]


@pytest.mark.parametrize("operation", ["add", "edit"])
def test_apply_reports_created_ids_with_bounded_scans(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, operation: str,
) -> None:
    database = tmp_path / "synthetic.sqlite"
    _database(database, 2)
    restored = load_project_state(database)
    save_project(database, replace(
        restored, metadata={"project_mode": "draft", "draft_schema_version": 1},
    ))
    plan = tmp_path / "plan.json"
    request = {"operation": operation, "write_scope": "draft", "text": "new label"}
    if operation == "add":
        request.update(target={"rack": "A01"}, start_u=3, end_u=3)
    else:
        request.update(selector={"device_id": "A01-00"})
    preview = conversation.preview_conversation_edit(database, request, plan)

    class CountedDevices(list[Device]):
        scans = 0

        def __iter__(self) -> Iterator[Device]:
            self.scans += 1
            return super().__iter__()

    state = conversation._state
    devices = CountedDevices(restored.devices)

    def counted_state(path: Path) -> tuple[RackProject, str, str | None]:
        project, revision, source_hash = state(path)
        return replace(project, devices=devices), revision, source_hash

    monkeypatch.setattr(conversation, "_state", counted_state)
    applied = conversation.apply_conversation_edit(database, plan, preview["token"], commit=True)
    assert applied["status"] == "applied"
    device = unique_device(load_project_state(database), {"device": "new label"})
    assert applied["created_device_ids"] == ([device["device_id"]] if operation == "add" else [])
    assert devices.scans <= 2


def test_validation_covers_mapped_units_beyond_a_gap(tmp_path: Path) -> None:
    database = tmp_path / "synthetic.sqlite"
    _database(database, 1)
    project = load_project_state(database)
    rack = project.racks[0]
    sparse = replace(rack, u_to_row={u: row for u, row in rack.u_to_row.items() if u != 3})
    placements = list(project.placements)
    placements[0] = replace(placements[0], end_u=100_000)
    save_project(database, replace(project, racks=[sparse, *project.racks[1:]],
                                   placements=placements))
    conflicts = validate_project(load_project_state(database))
    assert any(item.code == "placement-out-of-rack-bounds" for item in conflicts)
    overlap = next(item for item in conflicts if item.code == "overlapping-active-placements")
    assert set(overlap.entity_ids) == {f"A01-{index:02d}" for index in range(16)}


def _benchmark() -> None:
    """Median of seven warm-cache calls, with and without the public SQLite restore."""
    with TemporaryDirectory() as directory:
        database = Path(directory) / "synthetic.sqlite"
        _database(database, 96)
        project = load_project_state(database)
        requests = [
            ("devices", {"kind": "devices", "offset": 1500, "limit": 10}),
            ("free", {"kind": "free", "offset": 110, "limit": 10}),
            ("devices_filtered", {"kind": "devices", "selector": {"rack": "b01"}}),
            ("free_filtered", {"kind": "free", "selector": {"rack": "b01"}}),
        ]
        for name, request in requests:
            expected = query_project(project, request)
            for restore in (False, True):
                timings = []
                for _ in range(7):
                    gc.collect()
                    start = perf_counter()
                    snapshot = load_project_state(database) if restore else project
                    actual = query_project(snapshot, request)
                    timings.append((perf_counter() - start) * 1000)
                    assert actual == expected
                    del snapshot, actual
                print(f"{name} restore={restore} median_ms={median(timings):.3f}")


if __name__ == "__main__":
    _benchmark()
