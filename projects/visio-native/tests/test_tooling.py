"""sync_skill、slice_png 与 build-peer 的跨平台单元测试。"""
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

V_NS = 'http://schemas.microsoft.com/office/visio/2012/main'
R_NS = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
PKG_R_NS = 'http://schemas.openxmlformats.org/package/2006/relationships'


def _write_minimal_png(path: Path, width: int, height: int):
    ihdr = struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)
    path.write_bytes(b'\x89PNG\r\n\x1a\n' + struct.pack('>I', 13) + b'IHDR' + ihdr + b'\x00\x00\x00\x00')


def _write_vsdx(path: Path, page_w_attrs: str, page_h_attrs: str, shapes_xml: str, rel_target: str = 'page1.xml'):
    pages_xml = (
        f'<?xml version="1.0" encoding="utf-8"?>'
        f'<Pages xmlns="{V_NS}" xmlns:r="{R_NS}">'
        f'<Page ID="0" Name="Keep" NameU="Keep">'
        f'<PageSheet><Cell N="PageWidth" {page_w_attrs}/><Cell N="PageHeight" {page_h_attrs}/></PageSheet>'
        f'<Rel r:id="rId1"/></Page></Pages>'
    )
    pages_rels = (
        f'<?xml version="1.0" encoding="utf-8"?>'
        f'<Relationships xmlns="{PKG_R_NS}">'
        f'<Relationship Id="rId1" Type="http://schemas.microsoft.com/visio/2010/relationships/page" Target="{rel_target}"/>'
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


def _create_sample_source(src: Path):
    (src / 'scripts').mkdir(parents=True, exist_ok=True)
    (src / 'SKILL.md').write_text('---\nname: visio-native\ndescription: test\n---\nskill-v1\n', encoding='utf-8')
    (src / 'scripts' / 'tool.py').write_text('print(1)\n', encoding='utf-8')


class ToolingTests(unittest.TestCase):
    def test_sync_skill_installs_cleans_stale_caches_and_checks_parity(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src, tgt, bkp = base / 'src', base / 'tgt', base / 'backups'
            _create_sample_source(src)

            # 预埋合法 visio-native 目标目录及可清理的 obj/、__pycache__/ 缓存。
            (tgt / 'bridge' / 'obj').mkdir(parents=True)
            (tgt / 'bridge' / 'obj' / 'cache.json').write_text('{}', encoding='utf-8')
            (tgt / 'scripts' / '__pycache__').mkdir(parents=True)
            (tgt / 'scripts' / '__pycache__' / 'x.pyc').write_bytes(b'pyc')
            (tgt / 'SKILL.md').write_text('---\nname: visio-native\ndescription: old\n---\nold-skill\n', encoding='utf-8')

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

    def test_sync_skill_rejects_non_empty_non_visio_native_target(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src, tgt_no_md, tgt_other, bkp = base / 'src', base / 'non-skill', base / 'other-skill', base / 'backups'
            _create_sample_source(src)

            tgt_no_md.mkdir(parents=True)
            (tgt_no_md / 'important.txt').write_text('keep-me', encoding='utf-8')

            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, tgt_no_md, None, bkp)
            self.assertEqual((tgt_no_md / 'important.txt').read_text(encoding='utf-8'), 'keep-me')
            self.assertFalse(bkp.exists())

            cp = subprocess.run(
                [
                    sys.executable, '-B', str(ROOT / 'scripts' / 'sync_skill.py'),
                    '--source', str(src), '--target', str(tgt_no_md),
                    '--backup-dir', str(bkp), '--no-agents-link',
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cp.returncode, 1)
            self.assertEqual((tgt_no_md / 'important.txt').read_text(encoding='utf-8'), 'keep-me')
            self.assertFalse(bkp.exists())

            # 错误名称、缺少 frontmatter 起止边界及伪造前缀均应拒绝。
            for idx, bad_content in enumerate([
                '---\nname: other-skill\n---\n',
                'name: visio-native\n',
                '---\nname: visio-native-evil\n---\n',
                '---\nname: visio-native\n',
            ]):
                tgt_other = base / f'other-skill-{idx}'
                tgt_other.mkdir(parents=True)
                (tgt_other / 'SKILL.md').write_text(bad_content, encoding='utf-8')
                (tgt_other / 'notes.md').write_text('stay', encoding='utf-8')
                with self.assertRaises(ValueError):
                    sync_skill.sync_package(src, tgt_other, None, bkp)
                self.assertEqual((tgt_other / 'notes.md').read_text(encoding='utf-8'), 'stay')
                self.assertFalse(bkp.exists())

    def test_sync_skill_rejects_target_with_git_dir_file_or_symlink(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src, bkp = base / 'src', base / 'backups'
            _create_sample_source(src)

            # 1) 顶层 .git 目录
            tgt_dir = base / 'git-dir-tgt'
            (tgt_dir / '.git' / 'objects').mkdir(parents=True)
            (tgt_dir / '.git' / 'HEAD').write_text('ref: refs/heads/main\n', encoding='utf-8')
            (tgt_dir / 'SKILL.md').write_text('---\nname: visio-native\n---\n', encoding='utf-8')
            (tgt_dir / 'keep.txt').write_text('intact', encoding='utf-8')
            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, tgt_dir, None, bkp)
            self.assertTrue((tgt_dir / '.git' / 'HEAD').is_file())
            self.assertEqual((tgt_dir / 'keep.txt').read_text(encoding='utf-8'), 'intact')
            self.assertFalse(bkp.exists())

            # 2) 嵌套子目录 .git
            nested_tgt = base / 'nested-git-tgt'
            (nested_tgt / 'sub' / '.git').mkdir(parents=True)
            (nested_tgt / 'sub' / '.git' / 'config').write_text('[core]\n', encoding='utf-8')
            (nested_tgt / 'SKILL.md').write_text('---\nname: visio-native\n---\n', encoding='utf-8')
            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, nested_tgt, None, bkp)
            self.assertTrue((nested_tgt / 'sub' / '.git' / 'config').is_file())
            self.assertFalse(bkp.exists())

            # 3) .git 为普通文件（git worktree 形态）
            wt_tgt = base / 'git-file-tgt'
            wt_tgt.mkdir(parents=True)
            (wt_tgt / '.git').write_text('gitdir: /some/repo/.git/worktrees/wt\n', encoding='utf-8')
            (wt_tgt / 'SKILL.md').write_text('---\nname: visio-native\n---\n', encoding='utf-8')
            (wt_tgt / 'keep.txt').write_text('wt-intact', encoding='utf-8')
            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, wt_tgt, None, bkp)
            self.assertEqual((wt_tgt / '.git').read_text(encoding='utf-8'), 'gitdir: /some/repo/.git/worktrees/wt\n')
            self.assertEqual((wt_tgt / 'keep.txt').read_text(encoding='utf-8'), 'wt-intact')
            self.assertFalse(bkp.exists())

            # 4) .git 为符号链接形态
            if os.name != 'nt':
                ext_git = base / 'external-git-dir'
                ext_git.mkdir()
                (ext_git / 'HEAD').write_text('ref: refs/heads/main\n', encoding='utf-8')
                sym_tgt = base / 'git-sym-tgt'
                sym_tgt.mkdir(parents=True)
                os.symlink(ext_git, sym_tgt / '.git', target_is_directory=True)
                (sym_tgt / 'SKILL.md').write_text('---\nname: visio-native\n---\n', encoding='utf-8')
                (sym_tgt / 'keep.txt').write_text('sym-intact', encoding='utf-8')
                with self.assertRaises(ValueError):
                    sync_skill.sync_package(src, sym_tgt, None, bkp)
                self.assertTrue((sym_tgt / '.git').is_symlink())
                self.assertTrue((ext_git / 'HEAD').is_file())
                self.assertEqual((sym_tgt / 'keep.txt').read_text(encoding='utf-8'), 'sym-intact')
                self.assertFalse(bkp.exists())

    def test_sync_skill_rejects_regular_file_and_dangling_symlink_target(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src, bkp = base / 'src', base / 'backups'
            _create_sample_source(src)

            file_tgt = base / 'file-tgt'
            file_tgt.write_text('not-a-directory', encoding='utf-8')
            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, file_tgt, None, bkp)
            self.assertEqual(file_tgt.read_text(encoding='utf-8'), 'not-a-directory')
            self.assertFalse(bkp.exists())

            if os.name != 'nt':
                dangling_tgt = base / 'dangling-tgt'
                os.symlink(base / 'non-existent-dir', dangling_tgt)
                with self.assertRaises(ValueError):
                    sync_skill.sync_package(src, dangling_tgt, None, bkp)
                self.assertTrue(dangling_tgt.is_symlink())
                self.assertFalse((base / 'non-existent-dir').exists())
                self.assertFalse(bkp.exists())

    def test_sync_skill_rejects_internal_symlinks_without_external_write(self):
        if os.name == 'nt':
            self.skipTest('POSIX symlink semantics test')
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src, bkp = base / 'src', base / 'backups'
            _create_sample_source(src)

            # 1) target/SKILL.md 为指向外部文件的符号链接（即使外部文件含 name: visio-native）
            ext_skill = base / 'ext_SKILL.md'
            ext_skill.write_text('---\nname: visio-native\n---\nexternal-original\n', encoding='utf-8')
            tgt1 = base / 'tgt-skill-link'
            tgt1.mkdir()
            os.symlink(ext_skill, tgt1 / 'SKILL.md')
            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, tgt1, None, bkp)
            self.assertEqual(ext_skill.read_text(encoding='utf-8'), '---\nname: visio-native\n---\nexternal-original\n')
            self.assertFalse(bkp.exists())

            # 2) target/scripts 为指向外部目录的符号链接
            ext_dir = base / 'ext_scripts_dir'
            ext_dir.mkdir()
            (ext_dir / 'secret.txt').write_text('external-keep', encoding='utf-8')
            tgt2 = base / 'tgt-dir-link'
            tgt2.mkdir()
            (tgt2 / 'SKILL.md').write_text('---\nname: visio-native\n---\nlocal\n', encoding='utf-8')
            os.symlink(ext_dir, tgt2 / 'scripts', target_is_directory=True)
            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, tgt2, None, bkp)
            self.assertEqual((ext_dir / 'secret.txt').read_text(encoding='utf-8'), 'external-keep')
            self.assertFalse((ext_dir / 'tool.py').exists())
            self.assertFalse(bkp.exists())

            # 3) target/extra_link.txt 为多余符号链接（含有效或悬空）
            ext_extra = base / 'ext_extra.txt'
            ext_extra.write_text('untouched', encoding='utf-8')
            tgt3 = base / 'tgt-extra-link'
            tgt3.mkdir()
            (tgt3 / 'SKILL.md').write_text('---\nname: visio-native\n---\nlocal\n', encoding='utf-8')
            os.symlink(ext_extra, tgt3 / 'extra_link.txt')
            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, tgt3, None, bkp)
            self.assertTrue((tgt3 / 'extra_link.txt').is_symlink())
            self.assertEqual(ext_extra.read_text(encoding='utf-8'), 'untouched')
            self.assertFalse(bkp.exists())

    def test_sync_skill_rejects_non_symlink_agents_link_and_overlapping_paths(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src, tgt, bkp = base / 'src', base / 'tgt', base / 'backups'
            _create_sample_source(src)
            tgt.mkdir()
            (tgt / 'SKILL.md').write_text('---\nname: visio-native\n---\nold-tgt\n', encoding='utf-8')

            # 1) agents_link 为已存在普通目录（非符号链接）
            real_agents_dir = base / 'agents-real-dir'
            real_agents_dir.mkdir()
            (real_agents_dir / 'custom.txt').write_text('keep-agents', encoding='utf-8')
            with self.assertRaises(ValueError):
                sync_skill.sync_package(src, tgt, real_agents_dir, bkp)
            self.assertEqual((real_agents_dir / 'custom.txt').read_text(encoding='utf-8'), 'keep-agents')
            self.assertEqual((tgt / 'SKILL.md').read_text(encoding='utf-8'), '---\nname: visio-native\n---\nold-tgt\n')
            self.assertFalse(bkp.exists())

            # 2) backup_dir 位于 target 或 source 内部（含相等）
            for bad_bkp in (tgt, tgt / 'backups', src, src / 'backups'):
                with self.subTest(backup_dir=str(bad_bkp)):
                    with self.assertRaises(ValueError):
                        sync_skill.sync_package(src, tgt, None, bad_bkp)
                    self.assertFalse((tgt / 'backups').exists())
                    self.assertFalse((src / 'backups').exists())
                    self.assertEqual((tgt / 'SKILL.md').read_text(encoding='utf-8'), '---\nname: visio-native\n---\nold-tgt\n')

            # 3) agents_link 指向或位于 target/source 内部
            for bad_link in (tgt, tgt / 'nested' / 'link', src, src / 'nested' / 'link'):
                with self.subTest(agents_link=str(bad_link)):
                    with self.assertRaises(ValueError):
                        sync_skill.sync_package(src, tgt, bad_link, bkp)
                    self.assertFalse(bkp.exists())
                    self.assertFalse((tgt / 'nested').exists())
                    self.assertFalse((src / 'nested').exists())

    def test_sync_skill_preserves_venv_and_passes_check(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src, tgt, bkp = base / 'src', base / 'tgt', base / 'backups'
            _create_sample_source(src)

            tgt.mkdir(parents=True)
            (tgt / 'SKILL.md').write_text('---\nname: visio-native\n---\nold\n', encoding='utf-8')
            (tgt / '.venv' / 'lib' / 'python').mkdir(parents=True)
            (tgt / '.venv' / 'lib' / 'python' / 'x.pyc').write_bytes(b'venv-pyc')
            (tgt / '.venv' / 'lib' / '__pycache__').mkdir(parents=True)
            (tgt / '.venv' / 'lib' / '__pycache__' / 'v.pyc').write_bytes(b'venv-cache')
            if os.name != 'nt':
                (tgt / '.venv' / 'bin').mkdir(parents=True)
                os.symlink(sys.executable, tgt / '.venv' / 'bin' / 'python')
            (tgt / '__pycache__').mkdir(parents=True)
            (tgt / '__pycache__' / 'a.pyc').write_bytes(b'root-cache')

            rc, report = _run_main(
                sync_skill, '--source', str(src), '--target', str(tgt), '--backup-dir', str(bkp), '--no-agents-link',
            )
            self.assertEqual(rc, 0)
            self.assertTrue(report['ok'])
            self.assertFalse((tgt / '__pycache__').exists())
            self.assertTrue((tgt / '.venv' / 'lib' / 'python' / 'x.pyc').is_file())
            self.assertTrue((tgt / '.venv' / 'lib' / '__pycache__' / 'v.pyc').is_file())
            if os.name != 'nt':
                self.assertTrue((tgt / '.venv' / 'bin' / 'python').is_symlink())

            rc_chk, chk = _run_main(
                sync_skill, '--check', '--source', str(src), '--target', str(tgt), '--no-agents-link',
            )
            self.assertEqual(rc_chk, 0)
            self.assertTrue(chk['ok'])
            self.assertEqual(chk['stale_dirs'], [])
            self.assertEqual(chk['stale_files'], [])

    def test_sync_skill_rejects_dangerous_paths_and_symlinks(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src = base / 'parent' / 'src'
            bkp = base / 'backups'
            _create_sample_source(src)

            dangerous_targets = [
                Path.home(),
                Path('/'),
                src,
                src.parent,
                src / 'scripts',
            ]
            for bad_tgt in dangerous_targets:
                with self.subTest(target=str(bad_tgt)):
                    with self.assertRaises(ValueError):
                        sync_skill.sync_package(src, bad_tgt, None, bkp)
                    self.assertFalse(bkp.exists())

            real_tgt = base / 'real-tgt'
            real_tgt.mkdir()
            link_tgt = base / 'link-tgt'
            try:
                os.symlink(real_tgt, link_tgt, target_is_directory=True)
                with self.assertRaises(ValueError):
                    sync_skill.sync_package(src, link_tgt, None, bkp)
            except OSError:
                with patch.object(Path, 'is_symlink', return_value=True):
                    with self.assertRaises(ValueError):
                        sync_skill.sync_package(src, real_tgt, None, bkp)
            self.assertFalse(bkp.exists())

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
            _write_vsdx(vsdx, 'V="10.0"', 'V="5.0"', shapes)
            rc, payload = _run_main(
                slice_png, 'shapes',
                '--vsdx', str(vsdx), '--page', 'Keep', '--png', str(png),
                '--out', str(base / 'out'), '--match', 'sw-core', '--pad-inches', '0.5', '--dry-run',
            )
            self.assertEqual(rc, 0)
            self.assertEqual(payload['matched'], 1)
            s = payload['slices'][0]
            self.assertEqual((s['x'], s['y'], s['width'], s['height']), (300, 50, 400, 300))

    def test_slice_png_shapes_formula_fallback_and_leading_slash_target(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            png, vsdx = base / 'page.png', base / 'formula.vsdx'
            _write_minimal_png(png, 2000, 1000)
            # 模拟 Visio 2012 导出的 VSDX：公式 F 回退及 OPC 关系 Target 带前导斜杠。
            shapes = (
                '<Shape ID="1" NameU="sw-core">'
                '<Cell N="PinX" F="2.5"/><Cell N="PinY" F="4.0"/>'
                '<Cell N="Width" F="1.0"/><Cell N="Height" F="0.5"/>'
                '<Text>SW-CORE-01</Text></Shape>'
            )
            _write_vsdx(vsdx, 'F="10.0"', 'F="5.0"', shapes, rel_target='/visio/pages/page1.xml')
            rc, payload = _run_main(
                slice_png, 'shapes',
                '--vsdx', str(vsdx), '--page', 'Keep', '--png', str(png),
                '--out', str(base / 'out'), '--match', 'sw-core', '--pad-inches', '0.5', '--dry-run',
            )
            self.assertEqual(rc, 0)
            self.assertEqual(payload['page_size_in'], [10.0, 5.0])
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
            # 相邻切片在水平方向存在重叠。
            self.assertGreater(payload['slices'][0]['x'] + payload['slices'][0]['width'], payload['slices'][1]['x'])

    def test_build_peer_ps1_redirects_intermediate_output(self):
        text = (ROOT / 'bridge' / 'build-peer.ps1').read_text(encoding='utf-8')
        self.assertIn('BaseIntermediateOutputPath', text)
        self.assertIn('MSBuildProjectExtensionsPath', text)


if __name__ == '__main__':
    unittest.main()
