from pathlib import Path
from xml.etree import ElementTree
from zipfile import ZipFile

import pytest
from openpyxl import Workbook
from openpyxl.styles import Border, PatternFill

from racktool.core import scan_workbook


def _make_synthetic_workbook(path: Path) -> None:
    workbook = Workbook()
    single = workbook.active
    assert single is not None
    single.title = "单轴 12U"
    single.column_dimensions["A"].width = 8
    single.column_dimensions["B"].width = 24
    single.row_dimensions[2].height = 22
    single["A1"] = "U"
    single["B1"] = "设备"
    for offset, u_number in enumerate(range(12, 0, -1), start=2):
        single.cell(offset, 1, u_number)
    single.merge_cells("B2:B2")  # 1U mechanics
    single["B2"] = "交换机\n核心"
    single.merge_cells("B3:B4")  # 2U mechanics
    single["B3"] = "服务器 A"
    single.merge_cells("B5:B8")  # multi-U mechanics
    single["B5"] = "存储阵列\n四行占位"
    single["B3"].fill = PatternFill("solid", fgColor="00FF00")

    dual = workbook.create_sheet("双轴 10U")
    dual.append(["左 U", "设备区域", "右 U"])
    for row, u_number in enumerate(range(10, 0, -1), start=2):
        dual.cell(row, 1, u_number)
        dual.cell(row, 3, u_number)
    dual.merge_cells("B2:B4")
    dual["B2"] = "防火墙\n三行文本"
    workbook.save(path)


def _add_empty_fill_record(path: Path) -> None:
    with ZipFile(path) as archive:
        members = [(info, archive.read(info.filename)) for info in archive.infolist()]
    styles = next(payload for info, payload in members if info.filename == "xl/styles.xml")
    root = ElementTree.fromstring(styles)
    namespace = root.tag.split("}", 1)[0] + "}"
    fills = root.find(f"{namespace}fills")
    assert fills is not None
    ElementTree.SubElement(fills, f"{namespace}fill")
    fills.set("count", str(len(fills)))
    normalized = ElementTree.tostring(root, encoding="utf-8", xml_declaration=True)
    with ZipFile(path, "w") as archive:
        for info, payload in members:
            archive.writestr(info, normalized if info.filename == "xl/styles.xml" else payload)


def test_scanner_covers_synthetic_structure_and_is_deterministic(tmp_path: Path) -> None:
    path = tmp_path / "synthetic.xlsx"
    _make_synthetic_workbook(path)
    source_bytes = path.read_bytes()

    first = scan_workbook(path).to_dict()
    second = scan_workbook(path).to_dict()

    assert first == second
    assert path.read_bytes() == source_bytes
    assert [sheet["name"] for sheet in first["sheets"]] == ["单轴 12U", "双轴 10U"]
    assert first["sheets"][0]["used_range"] == "A1:B13"
    assert first["sheets"][0]["merged_ranges"] == ["B2", "B3:B4", "B5:B8"]
    assert first["sheets"][0]["row_heights"] == {"2": 22.0}
    assert first["sheets"][0]["column_widths"] == {"A": 8.0, "B": 24.0}
    assert first["sheets"][1]["merged_ranges"] == ["B2:B4"]
    assert any(cell["value"] == "交换机\n核心" for cell in first["sheets"][0]["cells"])
    cells = {cell["coordinate"]: cell for cell in first["sheets"][0]["cells"]}
    assert len(cells["B2"]["style_signature"]) == 16
    assert cells["B2"]["style_signature"] != cells["B3"]["style_signature"]


def test_scanner_rejects_non_xlsx(tmp_path: Path) -> None:
    path = tmp_path / "not-a-workbook.txt"
    path.write_text("not xlsx", encoding="utf-8")
    with pytest.raises(ValueError, match="only .xlsx"):
        scan_workbook(path)


def test_scanner_rejects_malformed_xlsx(tmp_path: Path) -> None:
    path = tmp_path / "malformed.xlsx"
    path.write_bytes(b"not an OOXML archive")

    with pytest.raises(ValueError, match="Invalid XLSX workbook"):
        scan_workbook(path)


def test_scanner_preserves_styled_blank_cells_without_expanding_content_range(
    tmp_path: Path,
) -> None:
    path = tmp_path / "styled-blank.xlsx"
    workbook = Workbook()
    sheet = workbook.active
    assert sheet is not None
    sheet["A1"] = "content"
    sheet["C3"].fill = PatternFill("solid", fgColor="00FF00")
    workbook.save(path)
    source_bytes = path.read_bytes()

    result = scan_workbook(path).to_dict()["sheets"][0]
    cells = {cell["coordinate"]: cell for cell in result["cells"]}

    assert result["used_range"] == "A1:A1"
    assert cells["C3"]["value"] is None
    assert cells["C3"]["style_signature"] != cells["A1"]["style_signature"]
    assert path.read_bytes() == source_bytes


def test_scanner_reads_excel_tolerated_empty_fill_without_touching_source(
    tmp_path: Path,
) -> None:
    path = tmp_path / "empty-fill.xlsx"
    _make_synthetic_workbook(path)
    _add_empty_fill_record(path)
    source_bytes = path.read_bytes()

    result = scan_workbook(path).to_dict()

    assert [sheet["name"] for sheet in result["sheets"]] == ["单轴 12U", "双轴 10U"]
    assert any(
        cell["value"] == "交换机\n核心" for cell in result["sheets"][0]["cells"]
    )
    assert path.read_bytes() == source_bytes


def _rewrite_archive_names_with_backslashes(path: Path) -> None:
    """Reproduce a Windows Excel package without using ZipFile name normalization.

    ``ZipInfo`` rewrites backslashes to forward slashes before writing.  The
    observed workbooks instead contain the backslash bytes directly in both
    local-file and central-directory names, so the regression has to patch
    those recorded names after a valid package has been created.
    """

    payload = path.read_bytes()
    with ZipFile(path) as archive:
        names = [info.filename.encode("utf-8") for info in archive.infolist()]
    for name in names:
        if b"/" not in name:
            continue
        replacement = name.replace(b"/", b"\\")
        count = payload.count(name)
        assert count == 2
        payload = payload.replace(name, replacement)
    path.write_bytes(payload)


def test_scanner_reads_windows_backslash_ooxml_paths_without_touching_source(
    tmp_path: Path,
) -> None:
    path = tmp_path / "windows-separators.xlsx"
    _make_synthetic_workbook(path)
    _rewrite_archive_names_with_backslashes(path)
    source_bytes = path.read_bytes()
    with ZipFile(path) as archive:
        # Windows normalizes ZipInfo.filename when reading; orig_filename keeps
        # the actual ZIP entry and proves the fixture contains backslashes.
        names = [info.orig_filename for info in archive.infolist()]
    assert names
    workbook_name = next(name for name in names if name.endswith("workbook.xml"))
    assert "/" not in workbook_name
    assert "\\" in workbook_name

    result = scan_workbook(path).to_dict()

    assert [sheet["name"] for sheet in result["sheets"]] == ["单轴 12U", "双轴 10U"]
    assert any(cell["value"] == "交换机\n核心" for cell in result["sheets"][0]["cells"])
    assert path.read_bytes() == source_bytes


def test_scanner_treats_omitted_border_sides_as_no_border(tmp_path: Path) -> None:
    path = tmp_path / "empty-border.xlsx"
    workbook = Workbook()
    sheet = workbook.active
    assert sheet is not None
    sheet["A1"] = "没有边框子项"
    sheet["A1"].border = Border()
    workbook.save(path)
    workbook.close()
    source_bytes = path.read_bytes()

    result = scan_workbook(path).to_dict()["sheets"][0]

    assert result["cells"][0]["value"] == "没有边框子项"
    assert len(result["cells"][0]["style_signature"]) == 16
    assert path.read_bytes() == source_bytes


def test_scanner_normalizes_missing_ooxml_manifest(tmp_path: Path) -> None:
    path = tmp_path / "missing-manifest.xlsx"
    with ZipFile(path, "w") as archive:
        archive.writestr("placeholder.txt", "not an OOXML workbook")
    source_bytes = path.read_bytes()

    with pytest.raises(ValueError, match="Invalid XLSX workbook"):
        scan_workbook(path)

    assert path.read_bytes() == source_bytes


def test_scanner_normalizes_malformed_ooxml_xml(tmp_path: Path) -> None:
    valid_path = tmp_path / "valid.xlsx"
    workbook = Workbook()
    workbook.save(valid_path)
    with ZipFile(valid_path) as archive:
        entries = {
            info.filename: archive.read(info.filename)
            for info in archive.infolist()
        }

    path = tmp_path / "malformed-xml.xlsx"
    entries["xl/workbook.xml"] = b"<workbook>"
    with ZipFile(path, "w") as archive:
        for name, payload in entries.items():
            archive.writestr(name, payload)
    source_bytes = path.read_bytes()

    with pytest.raises(ValueError, match="Invalid XLSX workbook"):
        scan_workbook(path)

    assert path.read_bytes() == source_bytes


def test_sparse_scan_preserves_cells_order_and_does_not_materialize_gaps() -> None:
    from racktool.core.workbook import _scan_sheet

    workbook = Workbook()
    sheet = workbook.active
    assert sheet is not None
    sheet["BZ90"].fill = PatternFill("solid", fgColor="00FF00")
    sheet["B8"] = "device"
    sheet.merge_cells("B8:B9")
    sheet["A4"] = 7
    initial = set(sheet._cells)
    report = _scan_sheet(sheet, 0)
    assert report.reported_dimension == "A1:BZ90"
    assert report.used_range == "A4:B8"
    assert [cell.coordinate for cell in report.cells] == ["A4", "B8", "BZ90"]
    assert set(sheet._cells) == initial
    assert report.cells[0].style_signature == report.cells[1].style_signature
    assert report.cells[2].style_signature != report.cells[1].style_signature


def test_out_of_range_u_label_does_not_abort_other_rack_analysis(tmp_path: Path) -> None:
    from racktool.core import analyze_workbook

    path = tmp_path / "labels.xlsx"
    workbook = Workbook()
    sheet = workbook.active
    assert sheet is not None
    sheet.merge_cells("A1:B1")
    sheet["A1"] = "A01"
    for unit in range(1, 5):
        sheet.cell(unit + 1, 1, unit)
    sheet["B2"] = "router"
    sheet["D1"] = "8" * 5000 + "U"
    workbook.save(path)
    result = analyze_workbook(path).sheets[0]
    assert [rack.rack_name for rack in result.racks] == ["A01"]
    assert [device.display_text for device in result.devices] == ["router"]


def test_read_normalization_only_repairs_standard_spreadsheet_fills() -> None:
    from racktool.core.ooxml import _normalize_empty_fills

    main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    xml = (f'<styleSheet xmlns="{main}" xmlns:x="urn:custom">'
           '<x:fills><x:fill/></x:fills><fills><fill/></fills></styleSheet>')
    result = _normalize_empty_fills(xml.encode())
    assert result is not None
    tree = ElementTree.fromstring(result)
    assert tree.find(f"{{{main}}}fills/{{{main}}}fill/{{{main}}}patternFill") is not None
    custom = tree.find("{urn:custom}fills/{urn:custom}fill")
    assert custom is not None and len(custom) == 0


def test_reader_refuses_ambiguous_duplicate_worksheet_parts(tmp_path: Path) -> None:
    path = tmp_path / "duplicate.xlsx"
    _make_synthetic_workbook(path)
    with ZipFile(path, "a") as archive, pytest.warns(UserWarning, match="Duplicate name"):
        archive.writestr("xl/worksheets/sheet1.xml", archive.read("xl/worksheets/sheet1.xml"))
    original = path.read_bytes()
    with pytest.raises(ValueError, match="Invalid XLSX workbook"):
        scan_workbook(path)
    assert path.read_bytes() == original


def test_unsupported_input_is_rejected_before_snapshot(tmp_path: Path, monkeypatch) -> None:
    from racktool.core import import_workbook
    from racktool.core import workbook as reader

    def unexpected_copy(*args):
        pytest.fail("unsupported input reached the copy stage")

    monkeypatch.setattr(reader.shutil, "copyfile", unexpected_copy)
    path = tmp_path / "not-a-workbook.csv"
    path.write_text("example", encoding="utf-8")
    with pytest.raises(ValueError, match="only .xlsx"):
        import_workbook(path)
