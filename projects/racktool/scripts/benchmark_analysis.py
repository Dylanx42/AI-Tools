"""Benchmark the public XLSX analyzer and its CLI on repeatable synthetic layouts."""
from __future__ import annotations

import argparse
import compileall
import gc
import hashlib
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path
from time import perf_counter

from openpyxl import Workbook
from openpyxl.styles import PatternFill

from racktool.core.analyzer import analyze_workbook


def make_layout(path: Path, racks: int, sparse: bool, *, rooms: int = 1) -> None:
    book = Workbook()
    sheet = book.active
    assert sheet is not None
    for index in range(racks):
        col = 1 + index * 4
        sheet.merge_cells(start_row=1, start_column=col, end_row=1, end_column=col + 2)
        sheet.cell(1, col, f"A{index:03}")
        for unit in range(1, 43):
            row = unit + 1
            sheet.cell(row, col, unit)
            sheet.cell(row, col + 2, unit)
            if unit % 4 == 1:
                sheet.merge_cells(start_row=row, start_column=col + 1,
                                  end_row=row + 1, end_column=col + 1)
                sheet.cell(row, col + 1, f"server-{unit}")
    if sparse:
        # A distant formatted blank extends the used dimension without adding rack data.
        sheet.cell(2500, 300).fill = PatternFill("solid", fgColor="eeeeee")
    for room in range(2, rooms + 1):
        book.copy_worksheet(sheet).title = f"Room {room}"
    book.save(path)
    book.close()


def measure(path: Path, samples: int) -> dict[str, object]:
    core_times, cli_times = [], []
    digest = None
    for _ in range(samples):
        gc.collect()
        start = perf_counter()
        analysis = analyze_workbook(path)
        core_times.append(perf_counter() - start)
        start = perf_counter()
        completed = subprocess.run([sys.executable, "-m", "racktool", "analyze", str(path)],
                                   capture_output=True, check=True)
        cli_times.append(perf_counter() - start)
        if json.loads(completed.stdout) != json.loads(json.dumps(analysis.to_dict())):
            raise ValueError("CLI and Core analysis disagree")
        current = hashlib.sha256(completed.stdout).hexdigest()
        if digest is not None and current != digest:
            raise ValueError("Repeated CLI results disagree")
        digest = current
    return {"core_seconds": statistics.median(core_times), "cli_seconds": statistics.median(cli_times),
            "samples": samples, "cli_sha256": digest}


def compare_sources(baseline: Path, samples: int) -> None:
    project = Path(__file__).resolve().parents[1]
    times: dict[str, dict[str, list[float]]] = {}
    digests: dict[str, str] = {}

    def record(name: str, version: str, elapsed: float, digest: str | None = None) -> None:
        times.setdefault(name, {"baseline": [], "candidate": []})[version].append(elapsed)
        if digest is not None and digests.setdefault(name, digest) != digest:
            raise ValueError(f"Output changed between benchmark samples for {name}")

    with tempfile.TemporaryDirectory(prefix="racktool-comparison-") as temp:
        root = Path(temp)
        versions = ("baseline", "candidate")
        for name, source in zip(versions, (baseline, project / "src"), strict=True):
            if not (source / "racktool" / "__init__.py").is_file():
                raise ValueError(f"Expected a RackTool src directory: {source}")
            shutil.copytree(source / "racktool", root / name / "racktool",
                            ignore=shutil.ignore_patterns("__pycache__"))
            if not compileall.compile_dir(root / name, quiet=1):
                raise ValueError(f"Could not compile {name}")
        rooms = root / "rooms.xlsx"
        make_layout(rooms, 1, False, rooms=12)
        for trial in range(samples):
            for name in (versions if trial % 2 == 0 else reversed(versions)):
                env = dict(os.environ, PYTHONPATH=str(root / name))
                result = subprocess.run(
                    [sys.executable, str(Path(__file__).resolve()), "--samples", "1"],
                    env=env, capture_output=True, check=True,
                )
                for line in result.stdout.splitlines():
                    row = json.loads(line)
                    record(f"{row['layout']}/core", name, row["core_seconds"])
                    record(f"{row['layout']}/cli", name, row["cli_seconds"], row["cli_sha256"])
                start = perf_counter()
                inspection = subprocess.run(
                    [sys.executable, "-m", "racktool", "layout", "inspect", str(rooms)],
                    env=env, capture_output=True, check=True,
                )
                elapsed = perf_counter() - start
                sheets = json.loads(inspection.stdout)["sheets"]
                if len(sheets) != 12 or any(s["profile_candidate"]["status"] != "ready_for_import" for s in sheets):
                    raise ValueError("12-room inspection did not recover every reviewed layout")
                record("12-sheet layout inspect/cli", name, elapsed,
                       hashlib.sha256(inspection.stdout).hexdigest())
                if trial < 3:
                    start = perf_counter()
                    workflow = subprocess.run(
                        [sys.executable, str(project / "scripts/verify_skill_workflows.py"),
                         "--output", str(root / f"evidence-{trial}-{name}")],
                        env=env, capture_output=True, check=True,
                    )
                    elapsed = perf_counter() - start
                    report = json.loads(workflow.stdout)
                    if report["status"] != "passed" or len(report["checks"]) != 6:
                        raise ValueError("Incomplete scripted workflow")
                    record("six workflows/cli", name, elapsed)
        for key, values in times.items():
            before, after = (statistics.median(values[name]) for name in versions)
            print(json.dumps({"operation": key, "baseline_seconds": before,
                              "candidate_seconds": after, "speedup": before / after,
                              "samples": len(values["candidate"]), "cli_sha256": digests.get(key)}))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--samples", type=int, default=5)
    parser.add_argument("--baseline-src", type=Path, help="compare a base checkout's src with this checkout")
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")
    if args.baseline_src:
        compare_sources(args.baseline_src, args.samples)
        return
    with tempfile.TemporaryDirectory() as temp:
        for name, racks, sparse in (("single", 1, False), ("room", 36, False), ("sparse", 1, True)):
            path = Path(temp) / f"{name}.xlsx"
            make_layout(path, racks, sparse)
            print(json.dumps({"layout": name, **measure(path, args.samples)}), flush=True)


if __name__ == "__main__":
    main()
