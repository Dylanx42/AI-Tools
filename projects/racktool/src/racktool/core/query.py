"""Bounded, deterministic selectors for conversational clients; text stays data."""
from __future__ import annotations

from collections.abc import Iterable, Iterator
from typing import Any, TypeVar

from racktool.models.domain import Device, Placement, Rack
from racktool.models.project import RackProject

_RACK_KEYS = {"room", "rack", "rack_id"}
_SELECTOR_KEYS = _RACK_KEYS | {"device", "contains", "start_u", "end_u", "device_id"}
_T = TypeVar("_T")


def validate_selector(value: Any) -> dict[str, Any]:
    if not isinstance(value, dict) or set(value) - _SELECTOR_KEYS:
        raise ValueError("selector 必须是对象，且只包含已定义的定位字段。")
    for key, item in value.items():
        if key in {"start_u", "end_u"}:
            if type(item) is not int or not 1 <= item <= 1000:
                raise ValueError("定位 U 位必须为 1–1000 的整数。")
        elif not isinstance(item, str) or not item or len(item) > 32767:
            raise ValueError("定位文字必须是非空字符串。")
    return dict(value)


def _text_matches(row: dict[str, Any], selector: dict[str, Any]) -> bool:
    for key, item in selector.items():
        if key == "contains":
            if item.casefold() not in str(row.get("device", "")).casefold():
                return False
        elif str(row.get(key, "")).casefold() != item.casefold():
            return False
    return True


def _matching_racks(project: RackProject, selector: dict[str, Any]) -> Iterator[Rack]:
    if set(selector) - _RACK_KEYS:
        raise ValueError("机柜定位只允许 room、rack、rack_id。")
    for rack in project.racks:
        if rack.status != "active":
            continue
        if selector and not _text_matches(
            {"rack_id": rack.rack_id, "room": rack.source_sheet, "rack": rack.rack_name}, selector
        ):
            continue
        yield rack


def _rack_row(rack: Rack) -> dict[str, Any]:
    return {"rack_id": rack.rack_id, "room": rack.source_sheet, "rack": rack.rack_name,
            "height_u": rack.height_u, "direction": rack.direction}


def rack_rows(project: RackProject, selector: dict[str, Any]) -> list[dict[str, Any]]:
    return [_rack_row(rack) for rack in _matching_racks(project, selector)]


def _matching_placements(
    project: RackProject, selector: dict[str, Any],
) -> Iterator[tuple[Placement, Rack, Device]]:
    rack_selector = {key: value for key, value in selector.items() if key in _RACK_KEYS}
    racks = {rack.rack_id: rack for rack in _matching_racks(project, rack_selector)}
    if not racks:
        return

    device_selector = {
        key: value for key, value in selector.items()
        if key not in _RACK_KEYS and key not in {"start_u", "end_u"}
    }
    devices = {device.device_id: device for device in project.devices}
    start, end = selector.get("start_u"), selector.get("end_u")
    for placement in project.placements:
        if (placement.status != "active" or (start is not None and start != placement.start_u)
                or (end is not None and end != placement.end_u)):
            continue
        rack = racks.get(placement.rack_id)
        device = devices.get(placement.device_id)
        if rack is None or device is None:
            continue
        if device_selector and not _text_matches(
            {"device_id": device.device_id, "device": device.display_text}, device_selector
        ):
            continue
        yield placement, rack, device


def _device_row(placement: Placement, rack: Rack, device: Device) -> dict[str, Any]:
    return {"device_id": device.device_id, "rack_id": rack.rack_id,
            "room": rack.source_sheet, "rack": rack.rack_name,
            "device": device.display_text, "start_u": placement.start_u,
            "end_u": placement.end_u, "height_u": placement.height_u}


def device_rows(project: RackProject, selector: dict[str, Any]) -> list[dict[str, Any]]:
    return [_device_row(*match) for match in _matching_placements(project, selector)]


def _page(matches: Iterable[_T], offset: int, limit: int) -> tuple[int, list[_T]]:
    page = []
    total = 0
    stop = offset + limit
    for match in matches:
        if offset <= total < stop:
            page.append(match)
        total += 1
    return total, page


def _free_rows(project: RackProject, racks: list[Rack]) -> list[dict[str, Any]]:
    if not racks:
        return []
    spans: dict[str, list[tuple[int, int]]] = {rack.rack_id: [] for rack in racks}
    for placement in project.placements:
        if placement.status == "active" and placement.rack_id in spans:
            low, high = sorted((placement.start_u, placement.end_u))
            spans[placement.rack_id].append((low, high))

    rows = []
    for rack in racks:
        # Sweep only mapped U values, including for sparse axes and overlapping spans.
        occupied = spans[rack.rack_id]
        occupied.sort(reverse=True)
        intervals: list[dict[str, int]] = []
        free_u = 0
        for unit in sorted(rack.u_to_row):
            while occupied and occupied[-1][1] < unit:
                occupied.pop()
            if occupied and occupied[-1][0] <= unit:
                continue
            free_u += 1
            if intervals and intervals[-1]["end_u"] == unit - 1:
                intervals[-1]["end_u"] = unit
                intervals[-1]["height_u"] += 1
            else:
                intervals.append({"start_u": unit, "end_u": unit, "height_u": 1})
        rows.append({**_rack_row(rack), "free_u": free_u, "free_ranges": intervals})
    return rows


def query_project(project: RackProject, request: dict[str, Any]) -> dict[str, Any]:
    """Return at most 100 rows with explicit pagination, never guess an ambiguous identity."""
    if not isinstance(request, dict) or set(request) - {"kind", "selector", "limit", "offset"}:
        raise ValueError("查询请求包含未知字段。")
    kind = request.get("kind", "devices")
    selector = validate_selector(request.get("selector", {}))
    limit, offset = request.get("limit", 50), request.get("offset", 0)
    if type(limit) is not int or not 1 <= limit <= 100 or type(offset) is not int or offset < 0:
        raise ValueError("limit 必须为 1–100，offset 必须是非负整数。")
    if kind == "devices":
        total, matches = _page(_matching_placements(project, selector), offset, limit)
        rows = [_device_row(*match) for match in matches]
    elif kind in ("racks", "free"):
        total, racks = _page(_matching_racks(project, selector), offset, limit)
        rows = _free_rows(project, racks) if kind == "free" else [_rack_row(rack) for rack in racks]
    else:
        raise ValueError("kind 只支持 devices、racks、free。")
    return {"status": "ok", "project_id": project.project_id, "kind": kind,
            "total": total, "offset": offset, "limit": limit,
            "next_offset": offset + limit if offset + limit < total else None,
            "rows": rows}


def unique_device(project: RackProject, selector: dict[str, Any]) -> dict[str, Any]:
    if not selector:
        raise ValueError("请提供机房、机柜、设备文字或 U 位定位，不选择默认设备。")
    total, matches = _page(_matching_placements(project, validate_selector(selector)), 0, 1)
    if total != 1:
        raise ValueError(f"设备定位得到 {total} 个候选，请补充机房、机柜、完整设备文字或 U 位；无需用户填写 ID。")
    return _device_row(*matches[0])


def unique_rack(project: RackProject, selector: dict[str, Any]) -> dict[str, Any]:
    if not selector:
        raise ValueError("请提供目标机房或机柜，不选择默认机柜。")
    total, racks = _page(_matching_racks(project, validate_selector(selector)), 0, 1)
    if total != 1:
        raise ValueError(f"机柜定位得到 {total} 个候选，请补充机房和机柜名；无需用户填写 ID。")
    return _rack_row(racks[0])
