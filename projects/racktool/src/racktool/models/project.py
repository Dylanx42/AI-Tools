from __future__ import annotations

from collections.abc import Iterable
from dataclasses import dataclass, field
from typing import Any, Literal

from racktool.models.domain import Device, Placement, Rack
from racktool.models.record import Record

MappingKind = Literal["rack_title", "device"]
ConflictSeverity = Literal["warning", "error"]


@dataclass(frozen=True, slots=True)
class SourceMapping(Record):
    mapping_id: str
    workbook_fingerprint: str
    sheet_name: str
    source_range: str
    mapping_kind: MappingKind
    device_id: str | None = None
    rack_id: str | None = None
    style_signature: str | None = None
    confidence: float | None = None


@dataclass(frozen=True, slots=True)
class IdentityConflict(Record):
    code: str
    severity: ConflictSeverity
    message: str
    entity_ids: list[str] = field(default_factory=list)
    candidate_refs: list[str] = field(default_factory=list)
    evidence: list[str] = field(default_factory=list)


def make_conflict(
    code: str,
    message: str,
    *,
    severity: ConflictSeverity = "error",
    entity_ids: list[str] | None = None,
    candidate_refs: list[str] | None = None,
    evidence: list[str] | None = None,
) -> IdentityConflict:
    return IdentityConflict(
        code=code,
        severity=severity,
        message=message,
        entity_ids=entity_ids or [],
        candidate_refs=candidate_refs or [],
        evidence=evidence or [],
    )


def distinct_conflicts(items: Iterable[IdentityConflict]) -> list[IdentityConflict]:
    seen: set[tuple[object, ...]] = set()
    result: list[IdentityConflict] = []
    for item in items:
        key = (
            item.code,
            item.severity,
            item.message,
            tuple(item.entity_ids),
            tuple(item.candidate_refs),
            tuple(item.evidence),
        )
        if key not in seen:
            seen.add(key)
            result.append(item)
    return result


@dataclass(frozen=True, slots=True)
class RackProject(Record):
    project_id: str
    source_workbook: str | None
    workbook_fingerprint: str | None
    layout_fingerprint: str | None
    profile_id: str | None
    racks: list[Rack] = field(default_factory=list)
    devices: list[Device] = field(default_factory=list)
    placements: list[Placement] = field(default_factory=list)
    mappings: list[SourceMapping] = field(default_factory=list)
    conflicts: list[IdentityConflict] = field(default_factory=list)
    metadata: dict[str, Any] = field(default_factory=dict)


@dataclass(frozen=True, slots=True)
class RescanResult(Record):
    project: RackProject
    accepted: bool = True
    conflicts: tuple[IdentityConflict, ...] = ()
    created_rack_ids: tuple[str, ...] = ()
    missing_rack_ids: tuple[str, ...] = ()
    created_device_ids: tuple[str, ...] = ()
    updated_device_ids: tuple[str, ...] = ()
    unchanged_device_ids: tuple[str, ...] = ()
    missing_device_ids: tuple[str, ...] = ()
