"""Executable architecture & layering rules for RackTool (replaces prose warnings)."""
from __future__ import annotations

import ast
import re
import subprocess
from dataclasses import replace
from pathlib import Path

from racktool.core.templates import create_empty_rack_project
from racktool.persistence import load_project, save_project

PROJECT_ROOT = Path(__file__).resolve().parents[2]
SRC_ROOT = PROJECT_ROOT / "src" / "racktool"
CORE_PACKAGES = ("core", "models", "persistence", "profiles")
FORBIDDEN_CORE_MODULES = (
    "racktool.gui",
    "racktool.cli",
    "PySide6",
    "PyQt5",
    "PyQt6",
    "tkinter",
    "openai",
    "anthropic",
    "google.genai",
    "mcp",
    "win32com",
    "comtypes",
    "pythoncom",
    "msvcrt",
)
MD_LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")


def _imported_modules(py_file: Path) -> set[str]:
    tree = ast.parse(py_file.read_text(encoding="utf-8"), filename=str(py_file))
    mods: set[str] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                mods.add(alias.name)
        elif isinstance(node, ast.ImportFrom) and node.module:
            mods.add(node.module)
    return mods


def test_core_packages_have_no_gui_cli_llm_or_com_imports() -> None:
    violations: list[str] = []
    for pkg in CORE_PACKAGES:
        for py_file in sorted((SRC_ROOT / pkg).rglob("*.py")):
            mods = _imported_modules(py_file)
            for mod in sorted(mods):
                if any(mod == bad or mod.startswith(bad + ".") for bad in FORBIDDEN_CORE_MODULES):
                    violations.append(f"{py_file.relative_to(PROJECT_ROOT)} imports {mod}")
    assert not violations, "\n".join(violations)


def test_core_has_no_windows_only_calls_or_hardcoded_c_drive_paths() -> None:
    violations: list[str] = []
    for py_file in sorted((SRC_ROOT / "core").rglob("*.py")):
        tree = ast.parse(py_file.read_text(encoding="utf-8"), filename=str(py_file))
        for node in ast.walk(tree):
            if isinstance(node, ast.Attribute) and node.attr in {"windll", "startfile"}:
                violations.append(f"{py_file.relative_to(PROJECT_ROOT)} uses .{node.attr}")
            if (
                isinstance(node, ast.Constant)
                and isinstance(node.value, str)
                and node.value.lower().startswith("c:\\")
            ):
                violations.append(
                    f"{py_file.relative_to(PROJECT_ROOT)} hardcodes {node.value!r}"
                )
    assert not violations, "\n".join(violations)


def test_no_nested_git_or_tracked_private_workbooks() -> None:
    assert not (PROJECT_ROOT / ".git").exists()
    repo_root = PROJECT_ROOT.parents[1]
    if (repo_root / ".git").exists():
        cp = subprocess.run(
            ["git", "-C", str(repo_root), "ls-files", "projects/racktool/samples/private"],
            capture_output=True,
            text=True,
            check=True,
        )
        bad = [
            line
            for line in cp.stdout.splitlines()
            if line.lower().endswith((".xlsx", ".sqlite"))
        ]
        assert not bad, f"Tracked private workbook/sqlite: {bad}"


def test_skill_frontmatter_and_internal_links_when_present() -> None:
    skill_dir = PROJECT_ROOT / "skills" / "racktool"
    skill_md = skill_dir / "SKILL.md"
    if not skill_md.is_file():
        return
    head = "\n".join(skill_md.read_text(encoding="utf-8").splitlines()[:6])
    assert "name: racktool" in head
    assert "description:" in head

    for target in MD_LINK_RE.findall(skill_md.read_text(encoding="utf-8")):
        if target.startswith(("http://", "https://", "#")):
            continue
        rel = target.split("#", 1)[0]
        if rel:
            assert (skill_md.parent / rel).exists(), f"Broken SKILL.md link: {target}"


def test_load_project_returns_deterministic_rack_id_order(tmp_path: Path) -> None:
    """FM-4 regression: SQLite persistence must sort racks by rack_id, not rowid."""
    project = create_empty_rack_project(count=3, height_u=42)
    reversed_project = replace(project, racks=list(reversed(project.racks)))
    db_path = tmp_path / "racks.sqlite"
    save_project(db_path, reversed_project)

    loaded = load_project(db_path)
    assert [rack.rack_id for rack in loaded.racks] == sorted(
        rack.rack_id for rack in project.racks
    )
