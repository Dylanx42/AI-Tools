"""Executable static contracts and core-script checksums for projects/visio-native."""
import hashlib
import importlib.util
from pathlib import Path
import re
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]

# Locked hashes from Mac + Parallels + Windows desktop Visio acceptance (2026-12-05).
# Update only after re-running live desktop Visio verification.
CORE_SCRIPT_SHA256 = {
    'scripts/demo.ps1': '33951905976eabf9626df4bdcb694c4e8341b8c31cbdd0588e02b124f21ab580',
    'scripts/native.ps1': '760eab9d0f508e750ff39be498aa254d2e1b05b7a55d4ce2b528728f4a77ee56',
    'scripts/render-copy.ps1': '687eba0ff22f0fc01c49729f3e2e983ad9cf2755c73eb9650380ee62479c5955',
    'scripts/visio.py': '36bf61d74a6a993739b861028262f166df0c527bdfbba899a8088908c53fa0fd',
}

FORBIDDEN_ARTIFACTS = {'.vsdx', '.png', '.svg', '.dll', '.exe'}
MD_LINK_RE = re.compile(r'\[[^\]]+\]\(([^)]+)\)')


class VisioContractTests(unittest.TestCase):
    def test_core_scripts_match_live_accepted_checksums(self):
        for rel, expected in CORE_SCRIPT_SHA256.items():
            # Normalize CRLF -> LF so Windows git autocrlf checkouts match the canonical LF digests.
            raw = (ROOT / rel).read_bytes().replace(b'\r\n', b'\n')
            actual = hashlib.sha256(raw).hexdigest()
            self.assertEqual(
                actual, expected,
                f'{rel} diverged from real-Visio accepted checksum; re-verify on desktop Visio before updating.',
            )

    def test_native_powershell_drawing_invariants(self):
        src = (ROOT / 'scripts' / 'native.ps1').read_text(encoding='utf-8')
        self.assertIn("Set-Cell $s 'BeginArrow' '0';Set-Cell $s 'EndArrow' '0'", src)
        self.assertIn("Set-Cell $s 'EndArrow' ([string]$Arrow)", src)
        self.assertIn("Set-Cell $s 'Char.Font' 'FONT(\"Arial\")';Set-Cell $s 'Char.AsianFont' 'FONT(\"Microsoft YaHei\")'", src)
        self.assertIn('$null=$s.SendToBack()', src)

    def test_no_binary_or_session_artifacts_committed(self):
        for path in ROOT.rglob('*'):
            if not path.is_file() or '__pycache__' in path.parts:
                continue
            self.assertNotIn(path.suffix.lower(), FORBIDDEN_ARTIFACTS, f'Forbidden binary artifact: {path}')
            self.assertNotEqual(path.name, 'connect.json', f'Session ticket leaked: {path}')

    def test_skill_frontmatter_and_internal_markdown_links(self):
        skill_md = ROOT / 'SKILL.md'
        if skill_md.is_file():
            head = '\n'.join(skill_md.read_text(encoding='utf-8').splitlines()[:6])
            self.assertIn('name: visio-native', head)
            self.assertIn('description:', head)

        for md in ROOT.rglob('*.md'):
            text = md.read_text(encoding='utf-8')
            for raw_target in MD_LINK_RE.findall(text):
                if raw_target.startswith(('http://', 'https://', '#')):
                    continue
                rel_target = raw_target.split('#', 1)[0]
                if not rel_target:
                    continue
                resolved = (md.parent / rel_target).resolve()
                # Skip links outside projects/visio-native/ when running under sparse-checkout CI.
                if ROOT.resolve() not in resolved.parents and resolved != ROOT.resolve():
                    continue
                self.assertTrue(resolved.exists(), f'Broken link {raw_target!r} in {md.relative_to(ROOT)}')

    def test_slice_png_visio2012_connector_and_formula_fallback(self):
        spec = importlib.util.spec_from_file_location('visio_slice_png', ROOT / 'scripts' / 'slice_png.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        ns = 'http://schemas.microsoft.com/office/visio/2012/main'
        connector_xml = (
            f'<Shape xmlns="{ns}" ID="10" NameU="Dynamic connector">'
            f'<Cell N="BeginX" V="1.5"/>'
            f'<Cell N="EndX" F="3.5"/>'
            f'<Cell N="EndArrow" F="13"/>'
            f'<Cell N="BeginArrow" V="" F="No Formula"/>'
            f'</Shape>'
        )
        shape_2d_xml = (
            f'<Shape xmlns="{ns}" ID="11" NameU="Switch">'
            f'<Cell N="PinX" V="4.0"/><Cell N="PinY" V="2.0"/>'
            f'</Shape>'
        )
        conn_el = ET.fromstring(connector_xml)
        box_el = ET.fromstring(shape_2d_xml)

        # FM-1 regression: real Visio 2012 connectors use BeginX/EndX without an explicit OneD attr/cell.
        self.assertTrue(mod.is_one_d_connector(conn_el))
        self.assertFalse(mod.is_one_d_connector(box_el))
        # FM-2 regression: read formula F when V is omitted, and ignore "No Formula" placeholders.
        self.assertEqual(mod.cell_value(conn_el, 'EndX'), '3.5')
        self.assertEqual(mod.cell_value(conn_el, 'EndArrow'), '13')
        self.assertIsNone(mod.cell_value(conn_el, 'BeginArrow'))


if __name__ == '__main__':
    unittest.main()
