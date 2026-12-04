"""Public transport and GUI staging contracts against a synthetic two-room project."""

import json
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

import pytest

from racktool.cli.main import main
from racktool.core import export as exporter
from racktool.gui.session import GuiSession
from tests.integration.test_room_export import make_rooms


def test_cli_and_gui_json_match_saved_state(
    tmp_path: Path, capsys: pytest.CaptureFixture[str],
) -> None:
    source = tmp_path / "合成机房.xlsx"
    make_rooms(source)
    session = GuiSession.open_project(source.with_suffix(".sqlite"))
    expected = json.dumps(session.project.to_dict(), ensure_ascii=False, sort_keys=True, indent=2)
    assert main(["project", "show", str(session.database_path)]) == 0
    captured = capsys.readouterr()
    assert captured.err == ""
    assert captured.out == expected + "\n"
    assert session.export_json(tmp_path / "清单.json").read_bytes() == captured.out.encode("utf-8")


@pytest.mark.parametrize("layout", ["standard", "source"])
def test_export_bounds_sheet_order_reads(tmp_path: Path, layout: str) -> None:
    source = tmp_path / "rooms.xlsx"
    make_rooms(source)
    with patch.object(exporter, "load_xlsx_workbook", wraps=exporter.load_xlsx_workbook) as loads:
        assert main([
            "export", str(source.with_suffix(".sqlite")), str(tmp_path / "out.xlsx"),
            "--layout", layout,
        ]) == 0
    # One order hint for the visible rows and one for the round-trip metadata.
    # Comparing device identities and rendering the diagram need no extra hint.
    assert sum(call.kwargs.get("read_only", False) for call in loads.call_args_list) <= 2


def test_restaging_uses_the_previewed_move_and_preserves_other_requests(tmp_path: Path) -> None:
    source = tmp_path / "rooms.xlsx"
    make_rooms(source)
    db = source.with_suffix(".sqlite")
    session = GuiSession.open_project(db)
    before = source.read_bytes(), db.read_bytes()
    rows = {row["rack_name"]: row for row in session.device_rows()}
    first, second = rows["A01"], rows["B01"]
    first_id, second_id = first["device_id"], second["device_id"]
    rack_id = first["rack_id"]
    assert not session.stage_move(first_id, rack_id, 1, 2).conflicts
    assert not session.stage_move(second_id, second["rack_id"], 1, 2).conflicts
    queue = list(session.pending_moves)
    preview = session.preview_staged_move(first_id, rack_id, 5, 4)
    assert not preview.conflicts
    assert session.pending_moves == queue
    assert session.stage_move(first_id, rack_id, 5, 4) == preview
    assert [move.device_id for move in session.pending_moves] == [second_id, first_id]
    assert (session.pending_moves[-1].start_u, session.pending_moves[-1].end_u) == (4, 5)
    assert not session.stage_move(first_id, rack_id, first["end_u"], first["start_u"]).conflicts
    assert session.pending_moves == [queue[1]]
    assert session.history[-1] == session.status_message == "目标位置未变化，未加入待同步"
    assert (source.read_bytes(), db.read_bytes()) == before


@pytest.mark.parametrize("batch", [False, True], ids=["single", "batch"])
def test_rejected_gui_write_retains_queue_and_cached_view(tmp_path: Path, batch: bool) -> None:
    source = tmp_path / "rooms.xlsx"
    make_rooms(source)
    db = source.with_suffix(".sqlite")
    session = GuiSession.open_project(db)
    row = session.device_rows()[0]
    assert not session.stage_move(row["device_id"], row["rack_id"], 1, 2).conflicts
    session.overview_sheet_names()
    cached_view = session.workbook_info
    assert cached_view is not None
    project = session.project
    queue = list(session.pending_moves)
    history = list(session.history)
    with ZipFile(source, "a") as workbook:
        workbook.comment = b"Synthetic external revision"
    before = source.read_bytes(), db.read_bytes()

    result = session.apply_pending_moves() if batch else session.apply_move()

    assert result.status == "rejected"
    assert session.last_result is result
    assert session.last_plan is not None
    assert session.project is project and session.workbook_info is cached_view
    assert session.pending_moves == queue
    assert session.history == [*history, result.message]
    assert session.status_message == result.message
    assert (source.read_bytes(), db.read_bytes()) == before
