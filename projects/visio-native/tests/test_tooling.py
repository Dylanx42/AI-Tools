"""Cross-platform unit tests for sync_skill, slice_png, diagnose, start_session, build-peer, and live_smoke."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def _load_mod(name: str, rel_path: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel_path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


sync_skill = _load_mod('visio_sync_skill', 'scripts/sync_skill.py')
slice_png = _load_mod('visio_slice_png', 'scripts/slice_png.py')
diagnose = _load_mod('visio_diagnose', 'scripts/diagnose.py')
start_session = _load_mod('visio_start_session', 'bridge/start_session.py')
live_smoke = _load_mod('visio_live_smoke', 'tests/live_smoke.py')

V_NS = 'http://schemas.microsoft.com/office/visio/2012/main'
R_NS = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
PKG_R_NS = 'http://schemas.openxmlformats.org/package/2006/relationships'


def _write_minimal_png(path: Path, width: int, height: int):
    ihdr = struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)
    path.write_bytes(b'\x89PNG\r\n\x1a\n' + struct.pack('>I', 13) + b'IHDR' + ihdr + b'\x00\x00\x00\x00')


def _write_vsdx(path: Path, page_w: float, page_h: float, shapes_xml: str):
    pages_xml = (
        f'<?xml version="1.0" encoding="utf-8"?>'
        f'<Pages xmlns="{V_NS}" xmlns:r="{R_NS}">'
        f'<Page ID="0" Name="Keep" NameU="Keep">'
        f'<PageSheet><Cell N="PageWidth" V="{page_w}"/><Cell N="PageHeight" V="{page_h}"/></PageSheet>'
        f'<Rel r:id="rId1"/></Page></Pages>'
    )
    pages_rels = (
        f'<?xml version="1.0" encoding="utf-8"?>'
        f'<Relationships xmlns="{PKG_R_NS}">'
        f'<Relationship Id="rId1" Type="http://schemas.microsoft.com/visio/2010/relationships/page" Target="page1.xml"/>'
        f'</Relationships>'
    )
    page1_xml = f'<?xml version="1.0" encoding="utf-8"?><PageContents xmlns="{V_NS}"><Shapes>{shapes_xml}</Shapes></PageContents>'
    with zipfile.ZipFile(path, 'w') as zf:
        zf.writestr('visio/pages/pages.xml', pages_xml)
        zf.writestr('visio/pages/_rels/pages.xml.rels', pages_rels)
        zf.writestr('visio/pages/page1.xml', page1_xml)


def _run_main(mod, *argv):
    buf = io.StringIO()
    with patch.object(sys, 'argv', [mod.__name__, *argv]), contextlib.redirect_stdout(buf):
        rc = mod.main()
    return rc, json.loads(buf.getvalue())


class ToolingTests(unittest.TestCase):
    def test_sync_skill_installs_cleans_stale_caches_and_checks_parity(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src, tgt, bkp = base / 'src', base / 'tgt', base / 'backups'
            (src / 'scripts').mkdir(parents=True)
            (src / 'SKILL.md').write_text('skill-v1', encoding='utf-8')
            (src / 'scripts' / 'tool.py').write_text('print(1)', encoding='utf-8')

            # Pre-seed target with stale obj/ and __pycache__/ artifacts
            (tgt / 'bridge' / 'obj').mkdir(parents=True)
            (tgt / 'bridge' / 'obj' / 'cache.json').write_text('{}', encoding='utf-8')
            (tgt / 'scripts' / '__pycache__').mkdir(parents=True)
            (tgt / 'scripts' / '__pycache__' / 'x.pyc').write_bytes(b'pyc')
            (tgt / 'SKILL.md').write_text('old-skill', encoding='utf-8')

            link_opts = ['--no-agents-link'] if os.name == 'nt' else ['--agents-link', str(base / 'agents-link')]
            rc, report = _run_main(
                sync_skill,
                '--source', str(src), '--target', str(tgt), '--backup-dir', str(bkp), *link_opts,
            )
            self.assertEqual(rc, 0)
            self.assertTrue(report['ok'])
            self.assertTrue(Path(report['backup']).is_dir())
            self.assertFalse((tgt / 'bridge' / 'obj').exists())
            self.assertFalse((tgt / 'scripts' / '__pycache__').exists())
            if os.name != 'nt':
                self.assertTrue((base / 'agents-link').is_symlink())
                self.assertEqual((base / 'agents-link').resolve(), tgt.resolve())

            rc_chk, chk = _run_main(
                sync_skill, '--check', '--source', str(src), '--target', str(tgt), *link_opts,
            )
            self.assertEqual(rc_chk, 0)
            self.assertTrue(chk['ok'])

            (tgt / 'SKILL.md').write_text('drifted', encoding='utf-8')
            rc_bad, bad = _run_main(
                sync_skill, '--check', '--source', str(src), '--target', str(tgt), *link_opts,
            )
            self.assertEqual(rc_bad, 2)
            self.assertFalse(bad['ok'])
            self.assertEqual(bad['mismatches'], ['SKILL.md'])

    def test_slice_png_ihdr_and_shapes_dry_run(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            png, vsdx = base / 'page.png', base / 'topo.vsdx'
            _write_minimal_png(png, 2000, 1000)
            shapes = (
                '<Shape ID="1" NameU="sw-core">'
                '<Cell N="PinX" V="2.5"/><Cell N="PinY" V="4.0"/>'
                '<Cell N="Width" V="1.0"/><Cell N="Height" V="0.5"/>'
                '<Text>SW-CORE-01</Text></Shape>'
                '<Shape ID="2" NameU="fw-edge">'
                '<Cell N="PinX" V="7.0"/><Cell N="PinY" V="2.0"/>'
                '<Cell N="Width" V="1.0"/><Cell N="Height" V="0.5"/>'
                '<Text>FW-EDGE-01</Text></Shape>'
            )
            _write_vsdx(vsdx, 10.0, 5.0, shapes)
            rc, payload = _run_main(
                slice_png, 'shapes',
                '--vsdx', str(vsdx), '--page', 'Keep', '--png', str(png),
                '--out', str(base / 'out'), '--match', 'sw-core', '--pad-inches', '0.5', '--dry-run',
            )
            self.assertEqual(rc, 0)
            self.assertEqual(payload['matched'], 1)
            s = payload['slices'][0]
            self.assertEqual((s['x'], s['y'], s['width'], s['height']), (300, 50, 400, 300))

    def test_slice_png_grid_overlap_dry_run(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            png = base / 'wide.png'
            _write_minimal_png(png, 1000, 800)
            rc, payload = _run_main(
                slice_png, 'grid', '--png', str(png), '--out', str(base / 'tiles'),
                '--cols', '2', '--rows', '2', '--overlap', '0.1', '--dry-run',
            )
            self.assertEqual(rc, 0)
            self.assertEqual(len(payload['slices']), 4)
            for tile in payload['slices']:
                self.assertGreaterEqual(tile['x'], 0)
                self.assertGreaterEqual(tile['y'], 0)
                self.assertLessEqual(tile['x'] + tile['width'], 1000)
                self.assertLessEqual(tile['y'] + tile['height'], 800)
            # Adjacent tiles overlap horizontally
            self.assertGreater(payload['slices'][0]['x'] + payload['slices'][0]['width'], payload['slices'][1]['x'])

    def test_diagnose_verify_diff_distinguishes_pp0_from_real_change(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            before, after_pp0, after_real = base / 'before.vsdx', base / 'after_pp0.vsdx', base / 'after_real.vsdx'
            _write_vsdx(before, 8, 6, '<Shape ID="1" NameU="lbl"><Text><cp IX="0"/><pp IX="0"/>Hello</Text></Shape>')
            _write_vsdx(after_pp0, 8, 6, '<Shape ID="1" NameU="lbl"><Text><cp IX="0"/>Hello</Text></Shape>')
            _write_vsdx(after_real, 8, 6, '<Shape ID="1" NameU="lbl"><Text><cp IX="0"/>Changed</Text></Shape>')

            rc1, d1 = _run_main(diagnose, 'verify-diff', '--before', str(before), '--after', str(after_pp0), '--keep', 'Keep')
            self.assertEqual(rc1, 2)
            self.assertTrue(d1['diagnostics'][0]['pp0_normalization_only'])
            self.assertEqual(d1['diagnostics'][0]['shape_diffs'], [])

            rc2, d2 = _run_main(diagnose, 'verify-diff', '--before', str(before), '--after', str(after_real), '--keep', 'Keep')
            self.assertEqual(rc2, 2)
            self.assertFalse(d2['diagnostics'][0]['pp0_normalization_only'])
            self.assertEqual(d2['diagnostics'][0]['shape_diffs'][0]['kind'], 'text_changed')

    def test_diagnose_probe_retry_respects_suspended_vm_and_retries_invalid_arg(self):
        suspended_list = subprocess.CompletedProcess(
            ['prlctl', 'list', '-a'], 0,
            stdout='UUID STATUS IP_ADDR NAME\n{1111} suspended - Windows 11\n', stderr='',
        )
        with patch.object(diagnose.subprocess, 'run', return_value=suspended_list) as mock_run:
            rc, payload = _run_main(diagnose, 'probe-retry', '--vm', 'Windows 11')
            self.assertEqual(rc, 3)
            self.assertFalse(payload['probed'])
            self.assertEqual(payload['status'], 'suspended')
            self.assertEqual(mock_run.call_count, 1)

        running_list = subprocess.CompletedProcess(
            ['prlctl', 'list', '-a'], 0,
            stdout='UUID STATUS IP_ADDR NAME\n{1111} running - Windows 11\n', stderr='',
        )
        transient_fail = subprocess.CompletedProcess(
            ['visio.py'], 255, stdout='', stderr='PrlJob_GetResult: Invalid argument.',
        )
        probe_ok = subprocess.CompletedProcess(
            ['visio.py'], 0, stdout='{"VisioRunning":false,"Documents":[]}', stderr='',
        )
        with patch.object(diagnose.subprocess, 'run', side_effect=[running_list, transient_fail, probe_ok]), \
             patch.object(diagnose.time, 'sleep'):
            rc, payload = _run_main(diagnose, 'probe-retry', '--vm', 'Windows 11', '--retries', '1', '--delay', '0.01')
            self.assertEqual(rc, 0)
            self.assertTrue(payload['probed'])
            self.assertEqual(payload['attempts'], 2)

    def test_start_session_builds_escaped_guest_ps_and_env_overrides(self):
        ps = start_session.build_guest_launch_ps(
            r"Z:\dir'1\connect.cmd", r"Z:\dir'2\connect.json",
            {'VISIO_BRIDGE_BASE': r'C:\BridgeBase', 'VISIO_BRIDGE_PEER': ''},
        )
        self.assertIn("$env:VISIO_BRIDGE_BASE='C:\\BridgeBase'", ps)
        self.assertNotIn('VISIO_BRIDGE_PEER', ps)
        self.assertIn("& 'Z:\\dir''1\\connect.cmd' 'Z:\\dir''2\\connect.json'", ps)

    def test_live_smoke_refuses_to_wake_suspended_vm(self):
        suspended = subprocess.CompletedProcess(
            ['prlctl', 'list', '-a'], 0,
            stdout='UUID STATUS IP_ADDR NAME\n{1111} suspended - Windows 11\n', stderr='',
        )
        with patch.object(live_smoke.subprocess, 'run', return_value=suspended):
            self.assertEqual(live_smoke.check_vm_running('Windows 11'), 'suspended')
            rc, payload = _run_main(live_smoke, '--vm', 'Windows 11')
            self.assertEqual(rc, 3)
            self.assertEqual(payload['status'], 'SKIPPED_VM_NOT_RUNNING')

    def test_build_peer_ps1_redirects_intermediate_output(self):
        text = (ROOT / 'bridge' / 'build-peer.ps1').read_text(encoding='utf-8')
        self.assertIn('BaseIntermediateOutputPath', text)
        self.assertIn('MSBuildProjectExtensionsPath', text)


if __name__ == '__main__':
    unittest.main()
