from __future__ import annotations

import hashlib
import json
import shutil
from collections.abc import Iterator
from contextlib import contextmanager
from datetime import date, datetime, time
from decimal import Decimal
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Any
from zipfile import BadZipFile

from openpyxl.cell.cell import Cell
from openpyxl.styles.borders import Side
from openpyxl.styles.colors import Color
from openpyxl.utils import get_column_letter
from openpyxl.utils.exceptions import InvalidFileException
from openpyxl.worksheet.worksheet import Worksheet

from racktool.core.ooxml import load_xlsx_workbook
from racktool.models.workbook import CellInfo, SheetInfo, WorkbookInfo


def _check_workbook_path(source: Path) -> None:
    if source.suffix.lower() != ".xlsx":
        raise ValueError("RackTool inspect currently supports only .xlsx files")
    if not source.is_file():
        raise FileNotFoundError(source)


@contextmanager
def captured_workbook(source: Path) -> Iterator[Path]:
    """Keep multi-pass reads on one version, including in read-only source directories."""
    _check_workbook_path(source)
    with TemporaryDirectory(prefix="racktool-read-") as directory:
        snapshot = Path(directory) / source.name
        shutil.copyfile(source, snapshot)
        try:
            yield snapshot
        except ValueError as error:
            if str(error) == f"Invalid XLSX workbook: {snapshot}":
                raise ValueError(f"Invalid XLSX workbook: {source}") from error
            raise


def _color(color: Color | None) -> dict[str, Any] | None:
    if color is None:
        return None
    color_type = color.type
    value = getattr(color, color_type, None) if color_type is not None else None
    return {
        "type": color_type,
        "value": value,
        "tint": color.tint,
    }


def _border_side(side: Side | None) -> dict[str, Any]:
    if side is None:
        return {"style": None, "color": None}
    return {
        "style": side.style,
        "color": _color(side.color),
    }


def _style_signature(cell: Cell) -> str:
    font = cell.font
    fill = cell.fill
    border = cell.border
    alignment = cell.alignment
    payload = {
        "alignment": {
            "horizontal": alignment.horizontal,
            "vertical": alignment.vertical,
            "wrap_text": alignment.wrap_text,
            "text_rotation": alignment.text_rotation,
        },
        "border": {
            side: _border_side(getattr(border, side))
            for side in ("left", "right", "top", "bottom")
        },
        "fill": {
            "fill_type": fill.fill_type,
            "fg_color": _color(fill.fgColor),
            "bg_color": _color(fill.bgColor),
        },
        "font": {
            "name": font.name,
            "size": font.sz,
            "bold": font.b,
            "italic": font.i,
            "underline": font.u,
            "color": _color(font.color),
        },
        "number_format": cell.number_format,
        "protection": {"locked": cell.protection.locked, "hidden": cell.protection.hidden},
    }
    encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()[:16]


def _json_value(value: Any) -> Any:
    if isinstance(value, (datetime, date, time)):
        return value.isoformat()
    if isinstance(value, Decimal):
        return str(value)
    if isinstance(value, (str, int, float, bool)) or value is None:
        return value
    return str(value)


def _used_range(cells: list[Cell]) -> str | None:
    if not cells:
        return None
    rows = [cell.row for cell in cells]
    columns = [cell.column for cell in cells]
    min_row, max_row = min(rows), max(rows)
    min_col, max_col = min(columns), max(columns)
    return f"{get_column_letter(min_col)}{min_row}:{get_column_letter(max_col)}{max_row}"


def _scan_sheet(sheet: Worksheet, index: int) -> SheetInfo:
    # Normal-mode Worksheet.iter_rows() allocates every missing cell inside the
    # bounding rectangle. openpyxl 3.x keeps materialized cells keyed by (row, col).
    scanned_cells = [
        cell for _, cell in sorted(sheet._cells.items())
        if isinstance(cell, Cell) and (cell.value is not None or cell.has_style)
    ]
    signatures: dict[int, str] = {}
    cells = []
    for cell in scanned_cells:
        style = cell.style_id
        if style not in signatures:
            signatures[style] = _style_signature(cell)
        cells.append(CellInfo(
            cell.coordinate, _json_value(cell.value), cell.data_type, signatures[style],
        ))
    row_heights = {
        str(row): float(dimension.height)
        for row, dimension in sorted(sheet.row_dimensions.items())
        if dimension.height is not None
    }
    column_widths = {
        column: float(dimension.width)
        for column, dimension in sorted(sheet.column_dimensions.items())
        if dimension.width is not None
    }
    return SheetInfo(
        name=sheet.title,
        index=index,
        state=sheet.sheet_state,
        # The original scanner included leading empty rows and columns in this field.
        reported_dimension=f"A1:{get_column_letter(sheet.max_column)}{sheet.max_row}",
        used_range=_used_range([cell for cell in scanned_cells if cell.value is not None]),
        cells=cells,
        merged_ranges=sorted(str(cell_range) for cell_range in sheet.merged_cells.ranges),
        row_heights=row_heights,
        column_widths=column_widths,
        default_row_height=sheet.sheet_format.defaultRowHeight,
        default_column_width=sheet.sheet_format.defaultColWidth,
    )


def scan_workbook(path: Path) -> WorkbookInfo:
    """Read XLSX structure without mutating the source workbook."""
    workbook_path = path.expanduser()
    _check_workbook_path(workbook_path)

    try:
        workbook = load_xlsx_workbook(workbook_path)
        try:
            sheets = [_scan_sheet(sheet, index) for index, sheet in enumerate(workbook.worksheets)]
            return WorkbookInfo(format="xlsx", sheets=sheets)
        finally:
            workbook.close()
    except (
        BadZipFile,
        InvalidFileException,
        KeyError,
        IndexError,
        SyntaxError,
        EOFError,
        ValueError,
    ) as error:
        raise ValueError(f"Invalid XLSX workbook: {workbook_path}") from error
