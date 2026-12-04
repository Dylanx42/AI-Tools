from __future__ import annotations

from pathlib import Path

from racktool.core.analyzer import (
    AnalysisOptions,
    CoordinateRackRule,
    analyze_workbook,
    recompute_analysis_issues,
)
from racktool.core.identity import sha256_file
from racktool.core.workbook import captured_workbook
from racktool.models.analysis import SheetAnalysis, WorkbookAnalysis
from racktool.profiles.fingerprint import fingerprint_analysis
from racktool.profiles.matcher import select_profile
from racktool.profiles.schema import (
    ApplicationStatus,
    LayoutProfile,
    ProfileApplication,
    ProfileError,
)
from racktool.profiles.storage import normalize_profile


def _ignored_devices(
    profile: LayoutProfile, sheets: tuple[SheetAnalysis, ...]
) -> tuple[str, ...]:
    ignored = {
        item.casefold() for item in profile.text.ignore_exact
    }
    if not ignored:
        return ()
    selected: list[str] = []
    for sheet in sheets:
        for device in sheet.devices:
            if device.display_text.strip().casefold() in ignored:
                selected.append(device.candidate_id)
    return tuple(selected)


def _filter_sheet(sheet: SheetAnalysis, ignored_ids: set[str]) -> SheetAnalysis:
    devices = [device for device in sheet.devices if device.candidate_id not in ignored_ids]
    device_ids = {device.candidate_id for device in devices}
    placements = [
        placement
        for placement in sheet.placements
        if placement.device_candidate_id in device_ids
    ]
    filtered = SheetAnalysis(
        name=sheet.name,
        u_axes=list(sheet.u_axes),
        racks=list(sheet.racks),
        devices=devices,
        placements=placements,
        issues=[],
    )
    filtered.issues.extend(recompute_analysis_issues(filtered))
    return filtered


def analysis_options(profile: LayoutProfile) -> AnalysisOptions:
    coordinate_rack = None
    if profile.rack.title_mode == "fixed_range":
        title_range = profile.rack.title_range
        device_range = profile.device_area.source_range
        left_column = profile.u_axis.left_column
        start_row = profile.u_axis.start_row
        end_row = profile.u_axis.end_row
        if (
            title_range is None
            or device_range is None
            or left_column is None
            or start_row is None
            or end_row is None
        ):
            raise ValueError("Validated fixed-range Profile is missing coordinate fields")
        coordinate_rack = CoordinateRackRule(
            title_range=title_range,
            left_axis_column=left_column,
            right_axis_column=profile.u_axis.right_column,
            start_row=start_row,
            end_row=end_row,
            device_range=device_range,
        )
    direction = profile.u_axis.direction
    return AnalysisOptions(
        axis_direction=None if direction == "any" else direction,
        axis_pairing=(
            None
            if coordinate_rack is None or profile.u_axis.pairing in {"any", "mixed"}
            else profile.u_axis.pairing
        ),
        allowed_heights=profile.u_axis.allowed_heights,
        max_missing_rows=profile.u_axis.max_missing_rows,
        coordinate_rack=coordinate_rack,
    )


def filter_analysis(analysis: WorkbookAnalysis, profile: LayoutProfile) -> WorkbookAnalysis:
    ignored = set(_ignored_devices(profile, tuple(analysis.sheets)))
    if not ignored:
        return analysis
    return WorkbookAnalysis(analysis.format, [_filter_sheet(sheet, ignored) for sheet in analysis.sheets])


def analyze_profiled_workbook(
    workbook_path: Path,
    profile: LayoutProfile,
) -> WorkbookAnalysis:
    """Analyze only Sheets safely matched by a validated Profile."""
    normalized = normalize_profile(profile)
    analysis = analyze_workbook(workbook_path, analysis_options(normalized))
    filtered = filter_analysis(analysis, normalized)
    selection = select_profile(normalized, filtered)
    if selection.status != "matched":
        raise ProfileError(
            f"Profile {normalized.profile_id} cannot be imported: {selection.message}"
        )
    selected_names = {
        item.sheet_name
        for item in selection.matches
        if item.status == "matched"
    }
    if not selected_names:
        raise ProfileError(f"Profile {normalized.profile_id} selected no Sheets")
    return WorkbookAnalysis(
        format=filtered.format,
        sheets=[sheet for sheet in filtered.sheets if sheet.name in selected_names],
    )


def apply_profile(
    workbook_path: Path,
    profile: LayoutProfile,
    *,
    dry_run: bool = True,
    force: bool = False,
) -> ProfileApplication:
    profile = normalize_profile(profile)
    with captured_workbook(workbook_path.expanduser()) as snapshot:
        analysis = analyze_workbook(snapshot, analysis_options(profile))
        return evaluate_profile(
            profile, analysis, filter_analysis(analysis, profile), sha256_file(snapshot),
            dry_run=dry_run, force=force,
        )


def evaluate_profile(
    profile: LayoutProfile, analysis: WorkbookAnalysis, filtered_analysis: WorkbookAnalysis,
    digest: str, *, dry_run: bool = True, force: bool = False,
) -> ProfileApplication:
    """Evaluate validated rules against analyses from the same workbook snapshot."""
    fingerprint = fingerprint_analysis(digest, analysis)
    selection = select_profile(profile, filtered_analysis)

    matches = selection.matches

    def stopped(status: ApplicationStatus, message: str) -> ProfileApplication:
        return ProfileApplication(
            status=status, profile_id=profile.profile_id, dry_run=dry_run, fingerprint=fingerprint,
            matches=matches, selected_sheets=(), ignored_device_candidate_ids=(), analysis=None,
            message=message,
        )

    if selection.status == "unmatched":
        return stopped("rejected", selection.message)
    if selection.status == "ambiguous" or (selection.status == "review_required" and not force):
        return stopped(selection.status, selection.message)

    selected_sheets = tuple(
        item.sheet_name for item in matches if item.status == "matched"
    )
    if not selected_sheets and force:
        review_sheets = tuple(
            item.sheet_name for item in matches if item.status == "review_required"
        )
        if len(review_sheets) > 1 and not profile.match.allow_multiple_sheets:
            return stopped("ambiguous", "Multiple Sheets require review; refuse to force a single-Sheet Profile")
        selected_sheets = review_sheets
    ignored_ids = _ignored_devices(
        profile,
        tuple(sheet for sheet in analysis.sheets if sheet.name in selected_sheets),
    )
    payload = None
    if not dry_run:
        selected = set(selected_sheets)
        sheets = [filtered if raw.name in selected else raw
                  for raw, filtered in zip(analysis.sheets, filtered_analysis.sheets, strict=True)]
        payload = WorkbookAnalysis(analysis.format, sheets).to_dict()
    action = "Dry-run selected" if dry_run else "Applied"
    return ProfileApplication(
        status="applied",
        profile_id=profile.profile_id,
        dry_run=dry_run,
        fingerprint=fingerprint,
        matches=matches,
        selected_sheets=selected_sheets,
        ignored_device_candidate_ids=ignored_ids,
        analysis=payload,
        message=f"{action} Profile {profile.profile_id} on {', '.join(selected_sheets)}",
    )
