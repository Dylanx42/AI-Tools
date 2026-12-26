"""sync_skill、slice_png 与 build-peer 的跨平台单元测试。"""
import contextlib
import errno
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
import zlib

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


def _synthetic_png(width, height, *, gradient=False):
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))

    header = struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)
    if gradient:
        rows = b''.join(b'\0' + b''.join(bytes((6*x, 8*y, 10)) for x in range(width)) for y in range(height))
    else:
        rows = (b'\0' + b'\x20\x60\x80' * width) * height
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header)
            + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b''))


def _first_rgb(data):
    # 首行首像素的滤波预测值为零，压缩流可以跨多个 IDAT 块。
    pos = 8
    compressed = bytearray()
    while pos < len(data):
        size, kind = struct.unpack_from('>I4s', data, pos)
        if kind == b'IDAT':
            compressed.extend(data[pos + 8:pos + 8 + size])
        pos += 12 + size
    return zlib.decompress(compressed)[1:4]


def _fake_sips(cmd, *, cwd, **kwargs):
    height, width = map(int, cmd[2:4])
    cropped = cwd / cmd[cmd.index('--out') + 1]
    with cropped.open('xb') as fh:
        fh.write(_synthetic_png(width, height))
    return cropped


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
            base = Path(td).resolve()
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
            base = Path(td).resolve()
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

    def test_dry_run_requires_current_png_and_finite_page_size(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, doc, out = base / '图.png', base / '图.vsdx', base / '预览'
            _write_minimal_png(png, 100, 100)
            args = ('shapes', '--vsdx', str(doc), '--page', 'Keep',
                    '--png', str(png), '--out', str(out), '--dry-run')
            for width, height in [('1e309', '10'), ('10', '1e309'), ('NaN', '1')]:
                _write_vsdx(doc, f'V="{width}"', f'V="{height}"', '')
                with self.subTest(width=width, height=height), self.assertRaisesRegex(ValueError, '有限'):
                    _run_main(slice_png, *args)
            _write_vsdx(doc, 'V="10"', 'V="10"', '')
            read_page = slice_png.load_vsdx_page

            def change_image(*values):
                result = read_page(*values)
                png.rename(base / '原图.png')
                _write_minimal_png(png, 200, 200)
                return result

            with patch.object(slice_png, 'load_vsdx_page', change_image):
                with self.assertRaisesRegex(ValueError, 'PNG 身份变化'):
                    _run_main(slice_png, *args)
            self.assertFalse(out.exists())
            self.assertEqual(slice_png.png_dimensions(base / '原图.png'), (100, 100))
            self.assertEqual(slice_png.png_dimensions(png), (200, 200))

    def test_vsdx_identity_keeps_one_source_during_planning(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, doc, out = base / '图.png', base / '图.vsdx', base / '切片'
            original = _synthetic_png(16, 12)
            png.write_bytes(original)
            args = ('shapes', '--vsdx', str(doc), '--page', 'Keep',
                    '--png', str(png), '--out', str(out), '--dry-run')
            dimensions = slice_png.png_dimensions
            modes = ['replace', 'append']
            if os.name == 'posix':
                modes.append('link')
            for mode in modes:
                _write_vsdx(doc, 'V="16"', 'V="12"', '')
                kept = base / ('原图-' + mode + '.vsdx')

                def change(*values):
                    if mode == 'append':
                        with doc.open('ab') as stream:
                            stream.write(b'changed')
                    else:
                        doc.rename(kept)
                        if mode == 'link':
                            doc.symlink_to(kept)
                        else:
                            doc.write_bytes(kept.read_bytes())
                    return dimensions(*values)

                with (self.subTest(mode=mode), patch.object(slice_png, 'png_dimensions', change),
                      patch.object(subprocess, 'run') as run):
                    with self.assertRaises((ValueError, OSError)):
                        _run_main(slice_png, *args)
                    run.assert_not_called()
                    self.assertFalse(out.exists())
                    self.assertEqual(png.read_bytes(), original)
                    if mode != 'append':
                        self.assertEqual(doc.read_bytes(), kept.read_bytes())

    def test_vsdx_reader_rejects_mutation_before_return(self):
        with tempfile.TemporaryDirectory() as td:
            doc = Path(td).resolve() / '图.vsdx'
            _write_vsdx(doc, 'V="10"', 'V="10"', '')
            collect = slice_png._page_shapes

            def mutate(xml):
                with doc.open('ab') as stream:
                    stream.write(b'modified')
                return collect(xml)

            with patch.object(slice_png, '_page_shapes', mutate):
                with self.assertRaises((OSError, ValueError)):
                    slice_png.load_vsdx_page(doc, 'Keep')

    def test_windows_handle_ctime_does_not_hide_real_changes(self):
        from types import SimpleNamespace

        with tempfile.TemporaryDirectory() as td:
            path = Path(td).resolve() / '图.png'
            path.write_bytes(_synthetic_png(16, 12))
            expected = path.stat()
            attrs = {k: getattr(expected, k) for k in ('st_mode', 'st_dev', 'st_ino',
                     'st_size', 'st_nlink', 'st_mtime_ns', 'st_ctime_ns')}
            attrs['st_ctime_ns'] += 1
            with patch.object(sys, 'platform', 'win32'):
                slice_png._verify_input(SimpleNamespace(**attrs), expected, handle=True)
                with self.assertRaises(ValueError):
                    slice_png._verify_input(SimpleNamespace(**attrs), expected)
                for key in ('st_size', 'st_nlink', 'st_ino', 'st_mtime_ns'):
                    changed = SimpleNamespace(**{**attrs, key: attrs[key] + 1})
                    with self.subTest(key=key), self.assertRaises(ValueError):
                        slice_png._verify_input(changed, expected, handle=True)

    def test_grid_fractional_overlap_snaps_integer_boundaries(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png = base / '图.png'
            _write_minimal_png(png, 1000, 1000)
            _, grid = _run_main(slice_png, 'grid', '--png', str(png),
                                '--out', str(base / '结果'), '--cols', '3', '--rows', '3',
                                '--overlap', '0.4', '--dry-run')
            self.assertEqual((grid['slices'][4]['x'], grid['slices'][4]['y']), (200, 200))

    def test_off_page_shapes_do_not_consume_limit_or_create_edge_strips(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, doc, out = base / '图.png', base / '图.vsdx', base / '切片'
            _write_minimal_png(png, 1000, 1000)
            centers = ((12, 1), (-0.5, 3), (5, 10.5), (7, -1), (10, 4))
            shapes = ''.join(
                f'<Shape ID="{i}" Name="框{i}"><Cell N="PinX" V="{x}"/>'
                f'<Cell N="PinY" V="{y}"/><Cell N="Width" V="1"/>'
                '<Cell N="Height" V="1"/></Shape>' for i, (x, y) in enumerate(centers)
            )
            _write_vsdx(doc, 'V="10"', 'V="10"', shapes)
            before = png.read_bytes(), doc.read_bytes()
            args = ('shapes', '--png', str(png), '--vsdx', str(doc), '--page', 'Keep',
                    '--out', str(out), '--dry-run', '--limit', '1')
            with contextlib.redirect_stderr(io.StringIO()) as notices:
                _, plan = _run_main(slice_png, *args, '--pad-inches', '0')
            self.assertEqual(notices.getvalue().count('页面外'), 4)
            self.assertEqual(plan['matched'], 1)
            self.assertEqual([(s['id'], s['x'], s['width']) for s in plan['slices']],
                             [('4', 950, 50)])
            with contextlib.redirect_stderr(io.StringIO()):
                _, padded = _run_main(slice_png, *args, '--pad-inches', '0.1')
            self.assertEqual(padded['slices'][0]['id'], '1')
            self.assertEqual(padded['slices'][0]['width'], 10)
            for invalid in ('NaN', 'inf', '-1'):
                with self.assertRaisesRegex(ValueError, 'pad-inches'):
                    _run_main(slice_png, *args, '--pad-inches', invalid)
            with self.assertRaisesRegex(ValueError, 'limit'):
                _run_main(slice_png, *args, '--limit', '-1')
            self.assertFalse(out.exists())
            self.assertEqual((png.read_bytes(), doc.read_bytes()), before)

    def test_slice_png_fractional_page_edges_before_limit(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, doc, out = base / '图.png', base / '图.vsdx', base / '切片'
            _write_minimal_png(png, 440, 440)
            # 四边扩边后恰好贴页，最后一个形状实际进入页面 0.01 像素。
            centers = ((-0.7, 2), (5.1, 2), (2, -0.7), (2, 5.1), (-0.6999, 2))
            shapes = ''.join(
                f'<Shape ID="{i}" Name="框{i}"><Cell N="PinX" V="{x}"/>'
                f'<Cell N="PinY" V="{y}"/><Cell N="Width" V="1"/>'
                '<Cell N="Height" V="1"/></Shape>' for i, (x, y) in enumerate(centers)
            )
            _write_vsdx(doc, 'V="4.4"', 'V="4.4"', shapes)
            with contextlib.redirect_stderr(io.StringIO()) as notices:
                _, plan = _run_main(slice_png, 'shapes', '--png', str(png), '--vsdx', str(doc),
                                    '--page', 'Keep', '--out', str(out), '--dry-run',
                                    '--pad-inches', '0.2', '--limit', '1')
            self.assertEqual(notices.getvalue().count('页面外'), 4)
            self.assertEqual(plan['matched'], 1)
            self.assertEqual([(s['id'], s['x'], s['width']) for s in plan['slices']], [('4', 0, 1)])
            self.assertFalse(out.exists())

    def test_slice_png_group_local_coordinates_and_pixel_rounding(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, doc, out = base / '图.png', base / '图.vsdx', base / '切片'
            _write_minimal_png(png, 1000, 1000)
            shapes = (
                '<Shape ID="1" Name="机柜" Type="Group"><Cell N="PinX" V="6"/><Cell N="PinY" V="7.5"/>'
                '<Cell N="Width" V="4"/><Cell N="Height" V="1"/><Cell N="LocPinX" V="1"/>'
                '<Cell N="ResizeMode" V="2"/><Shapes><Shape ID="2" Name="子组" Type="Group">'
                '<Cell N="PinX" V="1" F="Sheet.1!Width*0.25"/><Cell N="PinY" V="0.5"/>'
                '<Cell N="Width" V="2" F="Sheet.1!Width*0.5"/><Cell N="Height" V="0.5"/>'
                '<Shapes><Shape ID="3" Name="子设备"><Cell N="PinX" V="0.5"/><Cell N="PinY" V="0.2"/>'
                '<Cell N="Width" V="0.3"/><Cell N="Height" V="0.1"/></Shape></Shapes></Shape></Shapes></Shape>'
                '<Shape ID="4" Name="独立"><Cell N="PinX" V="1.005"/><Cell N="PinY" V="1"/>'
                '<Cell N="LocPinY" V="0"/><Cell N="Width" V="1"/><Cell N="Height" V="1"/></Shape>'
                '<Shape ID="5" Name="旋转"><Cell N="PinX" V="1"/><Cell N="PinY" V="1"/>'
                '<Cell N="Width" V="1"/><Cell N="Height" V="2"/><Cell N="Angle" V="1"/></Shape>'
            )
            _write_vsdx(doc, 'V="10"', 'V="10"', shapes)
            before = png.read_bytes(), doc.read_bytes()
            args = ('shapes', '--png', str(png), '--vsdx', str(doc), '--page', 'Keep',
                    '--pad-inches', '0', '--out', str(out))
            with contextlib.redirect_stderr(io.StringIO()) as warnings:
                _, plan = _run_main(slice_png, *args, '--dry-run')
            self.assertIn('ID=1', warnings.getvalue())
            self.assertIn('ID=5', warnings.getvalue())
            self.assertEqual([(s['id'], s['x'], s['y'], s['width'], s['height']) for s in plan['slices']],
                             [('1', 500, 200, 400, 100), ('4', 50, 800, 101, 100)])
            with contextlib.redirect_stderr(io.StringIO()) as warnings, patch.object(subprocess, 'run') as run:
                _, plan = _run_main(slice_png, *args, '--match', '子')
                run.assert_not_called()
            self.assertIn('跳过组内形状', warnings.getvalue())
            self.assertEqual((plan['matched'], plan['slices']), (0, []))
            self.assertFalse(out.exists())
            self.assertEqual((png.read_bytes(), doc.read_bytes()), before)

    def test_slice_png_grid_overlap_dry_run(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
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

    def test_slice_png_refuses_source_and_late_grid_collision_before_cropping(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png = base / 'r1_c1.png'
            _write_minimal_png(png, 100, 60)
            original = png.read_bytes()
            out = base / '切片'
            out.mkdir()
            existing = out / 'r1_c2.png'
            existing.write_bytes(b'keep')
            with patch.object(slice_png.subprocess, 'run') as run:
                for directory in (base, out):
                    for flags in ([], ['--dry-run']):
                        with self.subTest(directory=directory, flags=flags):
                            with self.assertRaises(ValueError if directory == base else FileExistsError):
                                _run_main(slice_png, 'grid', '--png', str(png), '--out', str(directory),
                                          '--rows', '1', '--cols', '2', *flags)
                run.assert_not_called()
            self.assertEqual(png.read_bytes(), original)
            self.assertEqual(existing.read_bytes(), b'keep')
            self.assertFalse((out / 'r1_c1.png').exists())

    def test_slice_png_chinese_names_and_existing_shape_output(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, vsdx, out = base / '图.png', base / '图.vsdx', base / '切片'
            _write_minimal_png(png, 100, 60)
            shapes = ''.join(
                f'<Shape ID="{i}" Name="{name}"><Cell N="PinX" V="{i}"/><Cell N="PinY" V="2"/>'
                '<Cell N="Width" V="1"/><Cell N="Height" V="1"/></Shape>'
                for i, name in enumerate(('核心 A', '核心/a', '核心_A', '机柜é', '机柜e\u0301'), 1)
            )
            _write_vsdx(vsdx, 'V="10"', 'V="6"', shapes)
            originals = png.read_bytes(), vsdx.read_bytes()
            args = ('shapes', '--vsdx', str(vsdx), '--page', 'Keep', '--png', str(png), '--out', str(out))
            _, plan = _run_main(slice_png, *args, '--dry-run')
            with io.TextIOWrapper(io.BytesIO(), encoding='cp1252', errors='strict') as stream:
                with (patch.object(sys, 'argv', ['slice_png', *args, '--dry-run']),
                      contextlib.redirect_stdout(stream)):
                    self.assertEqual(slice_png.main(), 0)
                stream.flush()
                self.assertEqual(json.loads(stream.buffer.getvalue().decode('ascii')), plan)
            self.assertFalse(out.exists())
            self.assertEqual([Path(s['file']).name for s in plan['slices']],
                             ['核心_A.png', '核心_a_2.png', '核心_A_3.png', '机柜é.png', '机柜e\u0301_2.png'])
            out.mkdir()
            existing = out / '核心_A_3.png'
            existing.write_bytes(b'keep')
            with patch.object(slice_png.subprocess, 'run') as run:
                with self.assertRaises(FileExistsError):
                    _run_main(slice_png, *args)
                run.assert_not_called()
            self.assertEqual(existing.read_bytes(), b'keep')
            self.assertEqual((png.read_bytes(), vsdx.read_bytes()), originals)

    def test_slice_png_refuses_linked_directory_and_dangling_output(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, out, link = base / '图.png', base / '切片', base / '链接'
            _write_minimal_png(png, 100, 60)
            original = png.read_bytes()
            out.mkdir()
            missing = base / '不存在.png'
            try:
                link.symlink_to(out, target_is_directory=True)
                (out / 'r1_c1.png').symlink_to(missing)
                source_link = base / '原图链接.png'
                source_link.symlink_to(png)
            except (OSError, NotImplementedError) as exc:
                self.skipTest(f'无法创建测试符号链接：{exc}')
            with patch.object(slice_png.subprocess, 'run') as run:
                with self.assertRaisesRegex(ValueError, '链接'):
                    _run_main(slice_png, 'grid', '--png', str(source_link), '--out', str(base / '新目录'))
                for directory in (link / '子目录', out):
                    with self.subTest(directory=directory), self.assertRaises((ValueError, FileExistsError)):
                        _run_main(slice_png, 'grid', '--png', str(png), '--out', str(directory))
                run.assert_not_called()
            self.assertTrue((out / 'r1_c1.png').is_symlink())
            self.assertFalse((base / '新目录').exists())
            self.assertFalse(missing.exists())
            self.assertFalse((out / '子目录').exists())
            self.assertEqual(png.read_bytes(), original)

    def test_slice_png_refuses_protected_directories(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            home, repo = base / '用户', base / '仓库'
            home.mkdir()
            repo.mkdir()
            marker = repo / '.git'
            marker.write_bytes(b'worktree')
            with patch.object(Path, 'home', return_value=home):
                for directory in (home, repo):
                    with self.subTest(directory=directory), self.assertRaises(ValueError):
                        slice_png._check_output_dir(directory)
            # 模拟解析到根目录，不对真实根目录尝试写入。
            with patch.object(Path, 'resolve', return_value=Path(base.anchor)), self.assertRaises(ValueError):
                slice_png._check_output_dir(base)
            self.assertEqual(marker.read_bytes(), b'worktree')

    def _private_temp(self, base):
        work = base / '系统私有临时目录'
        work.mkdir(mode=0o700)
        confstr = patch.object(os, 'confstr', return_value=str(work), create=True)
        confstr.start()
        self.addCleanup(confstr.stop)
        return work

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_exclusive_write_after_crop(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            self._private_temp(base)
            png, out = base / '图.png', base / '切片'
            _write_minimal_png(png, 100, 60)
            original = png.read_bytes()
            target = out / 'r1_c1.png'
            args = ('grid', '--png', str(png), '--out', str(out), '--rows', '1', '--cols', '1')

            real_link = os.link
            existing = _synthetic_png(3, 3, gradient=True)

            def concurrent_creation(src, dst, **kwargs):
                self.assertFalse(target.exists())
                with target.open('xb') as fh:
                    fh.write(existing)
                return real_link(src, dst, **kwargs)

            def failed_sips(cmd, **kwargs):
                _fake_sips(cmd, **kwargs)
                self.assertNotIn(str(png), cmd)
                raise subprocess.CalledProcessError(1, cmd, stderr=f'写入失败\n{png}\n{cmd[-3]}\x1b' + '长' * 500)

            with patch.object(slice_png.subprocess, 'run', side_effect=failed_sips):
                with self.assertRaisesRegex(ValueError, 'r1_c1.png.*写入失败') as error:
                    _run_main(slice_png, *args)
            message = str(error.exception)
            self.assertLess(len(message), 300)
            self.assertNotIn(str(png), message)
            self.assertNotIn('.slice-source-', message)
            self.assertNotIn('\x1b', message)
            self.assertEqual(len(message.splitlines()), 1)
            self.assertEqual(list(out.iterdir()), [])
            with patch.object(subprocess, 'run', side_effect=_fake_sips), patch.object(
                    os, 'link', side_effect=concurrent_creation):
                with self.assertRaisesRegex(FileExistsError, '拒绝覆盖'):
                    _run_main(slice_png, *args)
            self.assertEqual(target.read_bytes(), existing)
            self.assertEqual(list(out.iterdir()), [target])
            with patch.object(slice_png.subprocess, 'run', side_effect=_fake_sips):
                other = base / '另一目录'
                _, result = _run_main(slice_png, 'grid', '--png', str(png), '--out', str(other),
                                      '--rows', '1', '--cols', '1')
            self.assertEqual(Path(result['slices'][0]['file']).read_bytes(), _synthetic_png(100, 60))
            self.assertEqual(png.read_bytes(), original)

    def test_slice_png_rejects_parent_components_and_source_overlap(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, vsdx, out = base / '图.png', base / '图.vsdx', base / '切片'
            png.write_bytes(_synthetic_png(16, 12))
            _write_vsdx(vsdx, 'V="10"', 'V="6"', '')
            originals = png.read_bytes(), vsdx.read_bytes()
            out.mkdir()
            existing = out / 'r1_c2.png'
            existing.write_bytes(b'keep')
            missing = base / '不存在'
            with patch.object(slice_png.subprocess, 'run') as run:
                for flags in ([], ['--dry-run']):
                    for bad in (missing / '..' / out.name, out / '..' / out.name,
                                base / '.git' / '切片', png, png / '子目录', base):
                        with self.subTest(bad=bad, flags=flags), self.assertRaises(ValueError):
                            _run_main(slice_png, 'grid', '--png', str(png), '--out', str(bad),
                                      '--rows', '1', '--cols', '2', *flags)
                    for src, doc, dest in ((out / '..' / png.name, vsdx, out),
                                           (png, out / '..' / vsdx.name, out),
                                           (png, vsdx, missing / '..' / out.name)):
                        with self.assertRaisesRegex(ValueError, r'\.\.'):
                            _run_main(slice_png, 'shapes', '--png', str(src), '--vsdx', str(doc),
                                      '--page', 'Keep', '--out', str(dest), *flags)
                run.assert_not_called()
            self.assertFalse(missing.exists())
            self.assertFalse((base / '.git').exists())
            self.assertEqual(list(out.iterdir()), [existing])
            self.assertEqual(existing.read_bytes(), b'keep')
            self.assertEqual((png.read_bytes(), vsdx.read_bytes()), originals)

    def test_slice_png_reparse_point_and_non_mac_write(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            png, out = base / '图.png', base / '切片'
            png.write_bytes(_synthetic_png(16, 12))
            # 不依赖 Python 3.12 的 Path.is_junction()。
            with patch.object(slice_png, '_entry') as entry:
                entry.return_value.st_mode = 0o40700
                entry.return_value.st_file_attributes = 0x400
                with self.assertRaisesRegex(ValueError, '联接点'):
                    slice_png._check_output_dir(out)
            with patch.object(sys, 'platform', 'win32'), patch.object(slice_png.subprocess, 'run') as run:
                with self.assertRaisesRegex(ValueError, 'macOS'):
                    _run_main(slice_png, 'grid', '--png', str(png), '--out', str(out))
                run.assert_not_called()
            self.assertFalse(out.exists())
            self.assertEqual(png.read_bytes(), _synthetic_png(16, 12))

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_incomplete_crop_sync_and_copy_errors(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            work = self._private_temp(base)
            png, out = base / '图.png', base / '切片'
            original = _synthetic_png(16, 12)
            png.write_bytes(original)
            args = ('grid', '--png', str(png), '--out', str(out), '--cols', '1', '--rows', '1')

            def truncated(cmd, **kwargs):
                (kwargs['cwd'] / cmd[-1]).write_bytes(original[:-10])

            with patch.object(slice_png.subprocess, 'run', side_effect=truncated):
                with self.assertRaisesRegex(ValueError, '不完整'):
                    _run_main(slice_png, *args)
            self.assertEqual(list(out.iterdir()), [])
            self.assertEqual(next(work.iterdir()).read_bytes(), original[:-10])
            target = out / 'r1_c1.png'

            def interrupted(src, dest):
                dest.write(src.read(8))
                dest.flush()
                self.assertFalse(target.exists())
                self.assertEqual(next(out.iterdir()).read_bytes(), original[:8])
                raise OSError('复制中断')

            with patch.object(subprocess, 'run', side_effect=_fake_sips), patch.object(os, 'link') as link:
                with patch.object(slice_png.shutil, 'copyfileobj', side_effect=interrupted):
                    with self.assertRaisesRegex(OSError, '复制中断'):
                        _run_main(slice_png, *args)
                self.assertFalse(target.exists())
                self.assertEqual(list(out.iterdir()), [])
                with patch.object(slice_png.shutil, 'copyfileobj'), self.assertRaisesRegex(ValueError, '大小'):
                    _run_main(slice_png, *args)
                self.assertEqual(list(out.iterdir()), [])
                with patch.object(os, 'fsync', side_effect=OSError('空间不足')):
                    with self.assertRaisesRegex(OSError, '空间不足'):
                        _run_main(slice_png, *args)
                self.assertEqual(list(out.iterdir()), [])
                link.assert_not_called()
            self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_cross_volume_publish_and_directory_sync(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            work = self._private_temp(base)
            png = base / '图.png'
            original = _synthetic_png(16, 12)
            png.write_bytes(original)
            real_link, real_sync = os.link, os.fsync

            def link(src, dst, *, src_dir_fd, dst_dir_fd, follow_symlinks):
                # 模拟工作区和输出目录分卷，只有输出目录内的硬链接能成功。
                if not all(os.path.samestat(os.fstat(fd), out.stat()) for fd in (src_dir_fd, dst_dir_fd)):
                    raise OSError(errno.EXDEV, '跨卷链接')
                self.assertFalse(follow_symlinks)
                self.assertEqual(dst, target.name)
                self.assertEqual(src, Path(src).name)
                self.assertFalse(target.exists())
                self.assertEqual((out / src).read_bytes(), original)
                events.append('发布')
                real_link(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd, follow_symlinks=False)

            def sync(fd):
                if os.path.samestat(os.fstat(fd), out.stat()):
                    self.assertEqual(list(out.iterdir()), [target])
                    self.assertEqual(target.read_bytes(), original)
                    events.append('目录')
                    if fail:
                        raise OSError('目录同步失败')
                else:
                    self.assertFalse(target.exists())
                    self.assertTrue(os.path.samestat(os.fstat(fd), next(out.iterdir()).stat()))
                    events.append('文件')
                real_sync(fd)

            with (patch.object(subprocess, 'run', side_effect=_fake_sips),
                  patch.object(os, 'link', side_effect=link), patch.object(os, 'fsync', side_effect=sync)):
                for fail in (False, True):
                    out = base / ('同步失败' if fail else '另一卷')
                    target = out / 'r1_c1.png'
                    events = []
                    expected = self.assertRaisesRegex(OSError, '目录同步失败') if fail else contextlib.nullcontext()
                    with expected:
                        _run_main(slice_png, 'grid', '--png', str(png), '--out', str(out), '--cols', '1', '--rows', '1')
                    self.assertEqual(events, ['文件', '发布', '目录'])
                    self.assertEqual(target.read_bytes(), original)
                    self.assertEqual(target.stat().st_nlink, 1)
            self.assertEqual(list(work.iterdir()), [])
            self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_link_failure_and_staging_collision(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            work = self._private_temp(base)
            png, out = base / '图.png', base / '切片'
            original = _synthetic_png(16, 12)
            png.write_bytes(original)
            args = ('grid', '--png', str(png), '--out', str(out), '--cols', '1', '--rows', '1')
            with patch.object(subprocess, 'run', side_effect=_fake_sips):
                for error in (OSError(errno.ENOTSUP, '不支持'), OSError(errno.EXDEV, '跨卷'), NotImplementedError()):
                    with self.subTest(error=error), patch.object(os, 'link', side_effect=error):
                        with self.assertRaisesRegex(OSError, '硬链接.*r1_c1'):
                            _run_main(slice_png, *args)
                        self.assertEqual(list(out.iterdir()), [])
                occupied = out / '.slice-fixed.tmp'
                occupied.write_bytes(b'keep')
                with patch.object(slice_png.secrets, 'token_hex', return_value='fixed'):
                    with self.assertRaises(FileExistsError):
                        _run_main(slice_png, *args)
                self.assertEqual(list(out.iterdir()), [occupied])
                self.assertEqual(occupied.read_bytes(), b'keep')
            self.assertEqual(list(work.iterdir()), [])
            self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_replacement_during_link(self):
        for replaced in ('暂存名', '正式名', '链接失败时的暂存名'):
            with self.subTest(replaced=replaced), tempfile.TemporaryDirectory() as td:
                base = Path(td).resolve()
                self._private_temp(base)
                png, out = base / '图.png', base / '切片'
                original = _synthetic_png(16, 12)
                png.write_bytes(original)
                target = out / 'r1_c1.png'
                real_link = os.link
                failure = replaced == '链接失败时的暂存名'

                def link(src, dst, **kwargs):
                    if not failure:
                        real_link(src, dst, **kwargs)
                    path = target if replaced == '正式名' else out / src
                    path.rename(base / '已移走')
                    path.symlink_to(png)
                    if failure:
                        raise OSError(errno.ENOTSUP, '不支持')

                with patch.object(subprocess, 'run', side_effect=_fake_sips), patch.object(os, 'link', side_effect=link):
                    with self.assertRaisesRegex(OSError if failure else ValueError, '硬链接' if failure else '身份变化'):
                        _run_main(slice_png, 'grid', '--png', str(png), '--out', str(out), '--cols', '1', '--rows', '1')
                if replaced == '正式名':
                    self.assertEqual(list(out.iterdir()), [target])
                    self.assertTrue(target.is_symlink())
                else:
                    self.assertTrue(next(out.glob('.slice-*.tmp')).is_symlink())
                    if failure:
                        self.assertFalse(target.exists())
                    else:
                        self.assertEqual(target.read_bytes(), original)
                self.assertEqual((base / '已移走').read_bytes(), original)
                self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_directory_swap_before_sips_and_at_publish(self):
        for timing in ('扩边启动前', '裁剪启动前', '暂存时', '链接时'):
            with self.subTest(timing=timing), tempfile.TemporaryDirectory() as td:
                base = Path(td).resolve()
                work = self._private_temp(base)
                png, out, moved, other = (base / name for name in ('图.png', '切片', '原目录', '其他'))
                original = _synthetic_png(16, 12)
                png.write_bytes(original)
                other.mkdir()
                keep = other / '保留'
                keep.write_bytes(b'keep')
                args = ('grid', '--png', str(png), '--out', str(out), '--cols',
                        '2' if timing == '扩边启动前' else '1', '--rows', '1')
                real_open, real_link = os.open, os.link

                def swap():
                    out.rename(moved)
                    out.symlink_to(other, target_is_directory=True)

                def crop(cmd, **kwargs):
                    if timing in ('扩边启动前', '裁剪启动前'):
                        swap()
                    source = Path(cmd[-3])
                    self.assertEqual(source.parent, work)
                    self.assertFalse(source.samefile(png))
                    self.assertEqual(source.read_bytes(), original)
                    self.assertEqual(kwargs['cwd'], work)
                    self.assertEqual(kwargs['env']['TMPDIR'], str(work))
                    self.assertNotIn('preexec_fn', kwargs)
                    self.assertEqual(_fake_sips(cmd, **kwargs).parent, work)

                def stage(name, flags, *args, **kwargs):
                    if flags & os.O_CREAT:
                        self.assertTrue(flags & os.O_EXCL)
                        self.assertTrue(flags & os.O_NOFOLLOW)
                        self.assertIsNotNone(kwargs.get('dir_fd'))
                        if timing == '暂存时' and os.path.samestat(os.fstat(kwargs['dir_fd']), out.stat()):
                            swap()
                    return real_open(name, flags, *args, **kwargs)

                def publish(src, dst, **kwargs):
                    self.assertEqual(timing, '链接时')
                    swap()
                    return real_link(src, dst, **kwargs)

                with (patch.object(subprocess, 'run', side_effect=crop),
                      patch.object(os, 'open', side_effect=stage), patch.object(os, 'link', side_effect=publish)):
                    with self.assertRaisesRegex(ValueError, '链接'):
                        _run_main(slice_png, *args)
                if timing == '链接时':
                    self.assertEqual(list(moved.iterdir()), [moved / 'r1_c1.png'])
                    self.assertEqual((moved / 'r1_c1.png').read_bytes(), original)
                else:
                    self.assertEqual(list(moved.iterdir()), [])
                self.assertTrue(out.is_symlink())
                self.assertEqual(list(work.iterdir()), [])
                self.assertEqual(list(other.iterdir()), [keep])
                self.assertEqual(keep.read_bytes(), b'keep')
                self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_private_temp_initialization_failure(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            work = self._private_temp(base)
            png, out = base / '图.png', base / '切片'
            original = _synthetic_png(16, 12)
            png.write_bytes(original)
            args = ('grid', '--png', str(png), '--out', str(out), '--cols', '1', '--rows', '1')
            real_open = os.open

            def fail_open(path, *args, **kwargs):
                if path == work:
                    raise OSError('描述符耗尽')
                return real_open(path, *args, **kwargs)

            with patch.object(subprocess, 'run') as run:
                with patch.object(os, 'open', side_effect=fail_open), self.assertRaisesRegex(OSError, '耗尽'):
                    _run_main(slice_png, *args)
                work.chmod(0o755)
                with self.assertRaisesRegex(ValueError, '私有临时目录'):
                    _run_main(slice_png, *args)
                run.assert_not_called()
            self.assertEqual(list(work.iterdir()), [])
            self.assertEqual(list(out.iterdir()), [])
            self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_late_conflict_preserves_previous_slice_and_competing_file(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            self._private_temp(base)
            png, out = base / '图.png', base / '切片'
            original = _synthetic_png(16, 12)
            png.write_bytes(original)
            first, second = out / 'r1_c1.png', out / 'r1_c2.png'

            def compete(cmd, **kwargs):
                _fake_sips(cmd, **kwargs)
                if first.exists():
                    with second.open('xb') as fh:
                        fh.write(b'keep')

            with patch.object(subprocess, 'run', side_effect=compete):
                with self.assertRaisesRegex(FileExistsError, 'r1_c2'):
                    _run_main(slice_png, 'grid', '--png', str(png), '--out', str(out),
                              '--cols', '2', '--rows', '1', '--overlap', '0')
            self.assertEqual(set(out.iterdir()), {first, second})
            self.assertEqual(first.read_bytes(), _synthetic_png(8, 12))
            self.assertEqual(second.read_bytes(), b'keep')
            self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_does_not_remove_replaced_files(self):
        for timing in ('失败返回前', '首次校验前', '校验后', '暂存写入时'):
            with self.subTest(timing=timing), tempfile.TemporaryDirectory() as td:
                base = Path(td).resolve()
                work = self._private_temp(base)
                png, out, saved = base / '图.png', base / '切片', base / '原临时文件'
                original = _synthetic_png(16, 12)
                png.write_bytes(original)
                target = out / 'r1_c1.png'

                def replace(path, content):
                    path.rename(saved)
                    with path.open('xb') as fh:
                        fh.write(content)

                temp = None

                def crop(cmd, **kwargs):
                    nonlocal temp
                    temp = _fake_sips(cmd, **kwargs)
                    if timing == '失败返回前':
                        replace(temp, _synthetic_png(16, 12, gradient=True))
                        raise subprocess.CalledProcessError(1, cmd)
                    if timing == '首次校验前':
                        replace(temp, b'keep')

                def fail_publish(*args):
                    replace(temp, b'keep')
                    raise OSError('模拟发布失败')

                def write(src, dest):
                    replace(next(out.iterdir()), b'keep')
                    dest.write(src.read())

                injection = (patch.object(slice_png, '_publish_slice', side_effect=fail_publish)
                             if timing == '校验后' else patch.object(slice_png.shutil, 'copyfileobj', side_effect=write))
                with patch.object(subprocess, 'run', side_effect=crop), injection:
                    with self.assertRaisesRegex(ValueError, '处理失败|无效的 PNG|身份变化'):
                        _run_main(slice_png, 'grid', '--png', str(png), '--out', str(out), '--cols', '1', '--rows', '1')
                self.assertFalse(target.exists())
                if timing == '暂存写入时':
                    self.assertEqual(next(out.iterdir()).read_bytes(), b'keep')
                else:
                    expected = _synthetic_png(16, 12, gradient=True) if timing == '失败返回前' else b'keep'
                    self.assertEqual(next(work.iterdir()).read_bytes(), expected)
                self.assertEqual(saved.read_bytes(), original)
                self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_rejects_changes_during_snapshot(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            work = self._private_temp(base)
            png, out = base / '图.png', base / '切片'
            original = _synthetic_png(16, 12)
            open_png = slice_png._open_source

            @contextlib.contextmanager
            def change_before_recheck(path, expected):
                with open_png(path, expected) as source:
                    yield source
                    if source.tell() == 24:  # 只读图头时不干预
                        return
                    if mode == '替换':
                        png.rename(base / '旧图.png')
                    png.write_bytes(original)
                    # 保持字节数不变，明确改变修改时间，避免依赖文件系统时钟精度。
                    os.utime(png, ns=(expected.st_atime_ns, expected.st_mtime_ns - 2_000_000_000))

            for mode in ('同大小原地重写', '替换'):
                png.write_bytes(original)
                with (self.subTest(mode=mode), patch.object(slice_png, '_open_source', change_before_recheck),
                      patch.object(subprocess, 'run') as run):
                    with self.assertRaisesRegex(ValueError, 'PNG 身份变化'):
                        _run_main(slice_png, 'grid', '--png', str(png), '--out', str(out))
                    run.assert_not_called()
                    self.assertEqual(list(out.iterdir()), [])
                    self.assertEqual(list(work.iterdir()), [])
                    self.assertEqual(png.read_bytes(), original)
            self.assertEqual((base / '旧图.png').read_bytes(), original)

    @unittest.skipUnless(os.name == 'posix', '需要 POSIX 目录描述符')
    @patch.object(sys, 'platform', 'darwin')
    def test_slice_png_snapshot_refuses_links_and_preserves_replacement(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            work = self._private_temp(base)
            png, out = base / '图.png', base / '切片'
            original = _synthetic_png(16, 12)
            png.write_bytes(original)
            args = ('grid', '--png', str(png), '--out', str(out), '--cols', '1', '--rows', '1')
            snapshot = work / '.slice-source-fixed.png'
            with patch.object(slice_png.secrets, 'token_hex', return_value='fixed'):
                snapshot.symlink_to(png)
                with patch.object(subprocess, 'run') as run, self.assertRaises(FileExistsError):
                    _run_main(slice_png, *args)
                run.assert_not_called()
                self.assertTrue(snapshot.is_symlink())
                snapshot.rename(base / '占位链接')

                def swap(cmd, **kwargs):
                    self.assertEqual(Path(cmd[-3]), snapshot)
                    self.assertEqual(snapshot.stat().st_mode & 0o777, 0o600)
                    self.assertFalse(snapshot.samefile(png))
                    snapshot.rename(base / '已移走')
                    snapshot.symlink_to(png)
                    _fake_sips(cmd, **kwargs)

                with patch.object(subprocess, 'run', side_effect=swap), self.assertRaisesRegex(ValueError, '身份变化'):
                    _run_main(slice_png, *args)
                self.assertTrue(snapshot.is_symlink())
                self.assertEqual((base / '已移走').read_bytes(), original)
            os.link(png, base / '硬链接.png')
            with patch.object(subprocess, 'run') as run, self.assertRaisesRegex(ValueError, '链接'):
                _run_main(slice_png, *args)
            run.assert_not_called()
            self.assertEqual(list(out.iterdir()), [])
            self.assertEqual(png.read_bytes(), original)

    @unittest.skipUnless(sys.platform == 'darwin', '需要 macOS 原生 sips')
    def test_slice_png_native_sips_one_version_per_batch(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            work = self._private_temp(base)
            png, doc = base / '图.png', base / '图.vsdx'
            original = _synthetic_png(32, 24, gradient=True)
            changed = _synthetic_png(32, 24)
            shapes = ''.join(
                f'<Shape ID="{x}" Name="框{x}"><Cell N="PinX" V="{x}"/>'
                '<Cell N="PinY" V="12"/><Cell N="Width" V="8"/>'
                '<Cell N="Height" V="8"/></Shape>' for x in (8, 24)
            )
            _write_vsdx(doc, 'V="32"', 'V="24"', shapes)
            publish = slice_png._publish_slice

            def change_after_first(*args):
                publish(*args)
                if args[-1] == '框8.png':
                    if mode == '替换':
                        png.rename(base / '旧图.png')
                    png.write_bytes(changed)
                    self.assertEqual(os.path.samestat(before, png.stat()), mode == '原地')

            for mode in ('原地', '替换'):
                with self.subTest(mode=mode), patch.object(slice_png, '_publish_slice', change_after_first):
                    png.write_bytes(original)
                    before = png.stat()
                    _, plan = _run_main(slice_png, 'shapes', '--png', str(png), '--vsdx', str(doc),
                                        '--page', 'Keep', '--out', str(base / mode), '--pad-inches', '0')
                    self.assertEqual([_first_rgb(Path(s['file']).read_bytes()) for s in plan['slices']],
                                     [bytes((24, 64, 10)), bytes((120, 64, 10))])
                    self.assertEqual(png.read_bytes(), changed)
                    self.assertEqual(list(work.glob('.slice-*')), [])
            self.assertEqual((base / '旧图.png').read_bytes(), original)

    @unittest.skipUnless(sys.platform == 'darwin', '需要 macOS 原生 sips')
    def test_slice_png_native_sips_synthetic_grid(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            self._private_temp(base)
            png, out = base / '合成 图.png', base / '新目录' / '切片'
            original = _synthetic_png(32, 24, gradient=True)
            png.write_bytes(original)
            _, result = _run_main(slice_png, 'grid', '--png', str(png), '--out', str(out),
                                  '--rows', '2', '--cols', '2', '--overlap', '0')
            self.assertEqual(len(result['slices']), 4)
            self.assertEqual(len(list(out.iterdir())), 4)
            for item in result['slices']:
                path = Path(item['file'])
                self.assertEqual(slice_png.png_dimensions(path), (16, 12))
                data = path.read_bytes()
                self.assertIn(data[25], (2, 6))
                self.assertEqual(_first_rgb(data), bytes((6 * item['x'], 8 * item['y'], 10)))
            self.assertEqual(png.read_bytes(), original)

    def test_slice_png_split_idat(self):
        data = _synthetic_png(3, 3, gradient=True)
        size = struct.unpack_from('>I', data, 33)[0]
        compressed = data[41:41 + size]
        blocks = b''
        for part in (compressed[:2], compressed[2:]):
            blocks += struct.pack('>I', len(part)) + b'IDAT' + part + struct.pack('>I', zlib.crc32(b'IDAT' + part))
        self.assertEqual(_first_rgb(data[:33] + blocks + data[-12:]), bytes((0, 0, 10)))

    @unittest.skipUnless(sys.platform == 'darwin', '需要 macOS 原生 sips')
    def test_slice_png_native_sips_odd_shape_at_top(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            work = self._private_temp(base)
            png, doc = base / '合成图.png', base / '定位.vsdx'
            png.write_bytes(_synthetic_png(33, 25, gradient=True))
            _write_vsdx(doc, 'V="33"', 'V="25"', (
                '<Shape ID="1" Name="上沿"><Cell N="PinX" V="12.5"/><Cell N="PinY" V="20.5"/>'
                '<Cell N="Width" V="11"/><Cell N="Height" V="9"/></Shape>'))
            before = png.read_bytes(), doc.read_bytes()
            _, plan = _run_main(slice_png, 'shapes', '--png', str(png), '--vsdx', str(doc),
                                '--page', 'Keep', '--out', str(base / '切片'), '--pad-inches', '0')
            path = Path(plan['slices'][0]['file'])
            self.assertEqual(slice_png.png_dimensions(path), (11, 9))
            self.assertEqual(_first_rgb(path.read_bytes()), bytes((42, 0, 10)))
            self.assertEqual((png.read_bytes(), doc.read_bytes()), before)
            self.assertEqual(list(work.glob('.slice-*')), [])

    def test_build_peer_ps1_redirects_intermediate_output(self):
        text = (ROOT / 'bridge' / 'build-peer.ps1').read_text(encoding='utf-8')
        self.assertIn('BaseIntermediateOutputPath', text)
        self.assertIn('MSBuildProjectExtensionsPath', text)


if __name__ == '__main__':
    unittest.main()
