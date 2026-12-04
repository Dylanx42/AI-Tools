from __future__ import annotations

from io import BytesIO
from pathlib import Path
from typing import cast
from xml.etree import ElementTree
from zipfile import ZipFile

from openpyxl import load_workbook as _openpyxl_load_workbook
from openpyxl.workbook.workbook import Workbook

_STYLES_PART = "xl/styles.xml"


def _member_name(name: str) -> str:
    """Map Windows ZIP separators to the OOXML forward-slash part names.

    Some Excel builds store workbook parts as ``xl\\workbook.xml``.  The ZIP
    specification and openpyxl both address those parts with forward slashes,
    so the in-memory package uses the canonical names without rewriting source.
    """

    return name.replace("\\", "/")


def _normalize_empty_fills(styles_xml: bytes) -> bytes | None:
    """Treat an empty OOXML fill as the semantically equivalent no-fill pattern.

    Excel and WPS tolerate ``<fill/>`` entries, but openpyxl rejects the entire
    workbook because a fill has no pattern or gradient child.  The normalization
    is applied only to an in-memory package used by RackCore; the selected source
    workbook is never rewritten while it is being opened or scanned.
    """

    root = ElementTree.fromstring(styles_xml)
    namespace = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    if root.tag != f"{{{namespace}}}styleSheet":
        return None
    fills = root.find(f"{{{namespace}}}fills")
    if fills is None:
        return None

    changed = False
    for fill in fills.findall(f"{{{namespace}}}fill"):
        if len(fill):
            continue
        ElementTree.SubElement(fill, f"{{{namespace}}}patternFill", {"patternType": "none"})
        changed = True

    if not changed:
        return None
    return cast(
        bytes,
        ElementTree.tostring(root, encoding="utf-8", xml_declaration=True),
    )


def _normalized_package(path: Path) -> BytesIO | None:
    with ZipFile(path) as source:
        members = source.infolist()
        names = [_member_name(info.filename) for info in members]
        if len(names) != len(set(names)):
            raise ValueError("XLSX contains duplicate package parts")
        parts = dict(zip(names, members, strict=True))
        styles = parts.get(_STYLES_PART)
        normalized_styles = (
            _normalize_empty_fills(source.read(styles))
            if styles is not None
            else None
        )
        if normalized_styles is None and all(name == part.filename for name, part in parts.items()):
            return None

        output = BytesIO()
        with ZipFile(output, "w") as target:
            target.comment = source.comment
            for normalized_name, member in parts.items():
                payload = (
                    normalized_styles
                    if normalized_styles is not None and normalized_name == _STYLES_PART
                    else source.read(member)
                )
                member.filename = normalized_name
                target.writestr(member, payload)
        output.seek(0)
        return output


def load_xlsx_workbook(
    path: Path,
    *,
    read_only: bool = False,
    data_only: bool = False,
) -> Workbook:
    """Load an editable XLSX, tolerating Excel/WPS empty-fill style records."""

    normalized = _normalized_package(path)
    source: Path | BytesIO = normalized if normalized is not None else path
    return _openpyxl_load_workbook(
        source,
        read_only=read_only,
        data_only=data_only,
    )
