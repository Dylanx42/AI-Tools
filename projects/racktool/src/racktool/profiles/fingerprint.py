from __future__ import annotations

import hashlib
import json
from pathlib import Path
from typing import Any

from racktool.core.analyzer import analyze_workbook
from racktool.core.identity import sha256_file
from racktool.core.workbook import captured_workbook, scan_workbook
from racktool.models.analysis import SheetAnalysis, WorkbookAnalysis
from racktool.profiles.schema import WorkbookFingerprint


def _sheet_features(sheet: SheetAnalysis) -> dict[str, Any]:
    heights = sorted({rack.height_u for rack in sheet.racks})
    directions = sorted({rack.direction for rack in sheet.racks})
    return {
        "name": sheet.name,
        "u_axis_count": len(sheet.u_axes),
        "rack_count": len(sheet.racks),
        "rack_heights": heights,
        "u_directions": directions,
        "pairing": sheet.axis_pairing,
        "u_axes": [
            {
                "column_index": axis.column_index,
                "start_row": axis.start_row,
                "end_row": axis.end_row,
                "min_u": axis.min_u,
                "max_u": axis.max_u,
                "direction": axis.direction,
                "u_to_row": sorted(axis.u_to_row.items()),
            }
            for axis in sheet.u_axes
        ],
        "racks": [
            {
                "title_range": rack.title_range,
                "left_axis_column": rack.left_axis_column,
                "right_axis_column": rack.right_axis_column,
                "device_columns": list(rack.device_columns),
                "start_row": rack.start_row,
                "end_row": rack.end_row,
                "height_u": rack.height_u,
                "direction": rack.direction,
                "u_to_row": sorted(rack.u_to_row.items()),
            }
            for rack in sheet.racks
        ],
        "has_merged_title_above_axis": all(
            "merged rack title immediately above U axis" in rack.evidence
            for rack in sheet.racks
        )
        if sheet.racks
        else False,
        "height_inferred_from_u_axis": all(
            rack.height_u == max(rack.u_to_row) - min(rack.u_to_row) + 1
            for rack in sheet.racks
        )
        if sheet.racks
        else False,
    }


def _layout_payload(analysis: WorkbookAnalysis) -> dict[str, Any]:
    return {
        "schema_version": 1,
        "sheets": [_sheet_features(sheet) for sheet in analysis.sheets],
        "totals": {
            "sheets": len(analysis.sheets),
            "u_axes": sum(len(sheet.u_axes) for sheet in analysis.sheets),
            "racks": sum(len(sheet.racks) for sheet in analysis.sheets),
            "rack_heights": sorted(
                {
                    rack.height_u
                    for sheet in analysis.sheets
                    for rack in sheet.racks
                }
            ),
        },
    }


def fingerprint_workbook(
    path: Path, analysis: WorkbookAnalysis | None = None, *, expected_sha256: str | None = None,
) -> WorkbookFingerprint:
    """A cached/custom analysis is reusable when its input digest is supplied."""
    workbook_path = path.expanduser()
    with captured_workbook(workbook_path) as snapshot:
        digest = sha256_file(snapshot)
        if expected_sha256 is not None and expected_sha256 != digest:
            raise ValueError("Analysis SHA256 does not match the current workbook")
        if analysis is None or expected_sha256 is None:
            analysis = analyze_workbook(snapshot)
        else:
            scan_workbook(snapshot)
        return fingerprint_analysis(digest, analysis)


def fingerprint_analysis(digest: str, analysis: WorkbookAnalysis) -> WorkbookFingerprint:
    """Fingerprint an analysis calculated from the specified source bytes."""
    payload = _layout_payload(analysis)
    encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return WorkbookFingerprint(
        schema_version=1,
        workbook_sha256=digest,
        layout_sha256=hashlib.sha256(encoded.encode("utf-8")).hexdigest(),
        features=payload,
    )
