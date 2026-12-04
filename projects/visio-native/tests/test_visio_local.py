"""Cross-platform unit tests for local VSDX ZIP inspect and verify."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/visio.py'
spec = importlib.util.spec_from_file_location('visio_local_cli', SCRIPT)
visio = importlib.util.module_from_spec(spec)
spec.loader.exec_module(visio)

V_NS = 'http://schemas.microsoft.com/office/visio/2012/main'
R_NS = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
PKG_R_NS = 'http://schemas.openxmlformats.org/package/2006/relationships'


def _build_vsdx(path: Path, pages_spec):
    """Write a minimal valid VSDX ZIP archive with the given page specs."""
    page_nodes = []
    rel_nodes = []
    with zipfile.ZipFile(path, 'w') as zf:
        for idx, spec_item in enumerate(pages_spec, start=1):
            rid = f'rId{idx}'
            part_rel = f'page{idx}.xml'
            page_nodes.append(
                f'<Page ID="{spec_item["id"]}" Name="{spec_item["name"]}" NameU="{spec_item["name"]}">'
                f'<Rel r:id="{rid}"/></Page>'
            )
            rel_nodes.append(
                f'<Relationship Id="{rid}" Type="http://schemas.microsoft.com/visio/2010/relationships/page" '
                f'Target="{part_rel}"/>'
            )
            shapes_xml = ''.join(
                f'<Shape ID="{s["id"]}" NameU="{s["name"]}">'
                f'<Cell N="PinX" V="{s.get("x", "1")}"/>'
                f'<Cell N="PinY" V="{s.get("y", "2")}"/>'
                f'<Cell N="Width" V="{s.get("w", "0.6")}"/>'
                f'<Cell N="Height" V="{s.get("h", "0.5")}"/>'
                f'<Text>{s.get("text", "")}</Text>'
                f'</Shape>'
                for s in spec_item.get('shapes', [])
            )
            page_xml = (
                f'<?xml version="1.0" encoding="utf-8"?>'
                f'<PageContents xmlns="{V_NS}">'
                f'<Shapes>{shapes_xml}</Shapes>'
                f'</PageContents>'
            )
            zf.writestr(f'visio/pages/{part_rel}', page_xml)
            if 'rels' in spec_item:
                zf.writestr(f'visio/pages/_rels/{part_rel}.rels', spec_item['rels'])

        pages_xml = (
            f'<?xml version="1.0" encoding="utf-8"?>'
            f'<Pages xmlns="{V_NS}" xmlns:r="{R_NS}">{"".join(page_nodes)}</Pages>'
        )
        pages_rels = (
            f'<?xml version="1.0" encoding="utf-8"?>'
            f'<Relationships xmlns="{PKG_R_NS}">{"".join(rel_nodes)}</Relationships>'
        )
        zf.writestr('visio/pages/pages.xml', pages_xml)
        zf.writestr('visio/pages/_rels/pages.xml.rels', pages_rels)


class VisioLocalTests(unittest.TestCase):
    def _run_cli(self, *argv):
        buf = io.StringIO()
        with patch.object(sys, 'argv', ['visio.py', *argv]), contextlib.redirect_stdout(buf):
            rc = visio.main()
        return rc, json.loads(buf.getvalue())

    def test_inspect_lists_pages_and_counts(self):
        with tempfile.TemporaryDirectory() as td:
            vsdx = Path(td) / 'sample.vsdx'
            _build_vsdx(vsdx, [
                {'id': '0', 'name': 'Overview', 'shapes': [{'id': '1', 'name': 'node-a', 'text': 'CORE-1'}]},
                {'id': '4', 'name': 'Logical', 'shapes': []},
            ])
            rc, payload = self._run_cli('inspect', str(vsdx))
            self.assertEqual(rc, 0)
            self.assertEqual([(p['name'], p['id'], p['shapes']) for p in payload['pages']],
                             [('Overview', '0', 1), ('Logical', '4', 0)])

    def test_inspect_page_detail_name_filter_and_limit(self):
        with tempfile.TemporaryDirectory() as td:
            vsdx = Path(td) / 'detail.vsdx'
            _build_vsdx(vsdx, [{
                'id': '0',
                'name': 'Logical',
                'shapes': [
                    {'id': '1', 'name': 'sw-core-1', 'x': '3', 'y': '5', 'text': 'LAB-SW-1'},
                    {'id': '2', 'name': 'sw-core-2', 'x': '6', 'y': '5', 'text': 'LAB-SW-2'},
                    {'id': '3', 'name': 'fw-edge-1', 'x': '3', 'y': '7', 'text': 'LAB-FW-1'},
                ],
            }])
            rc, payload = self._run_cli('inspect', str(vsdx), '--page', 'Logical', '--name', 'sw-core', '--limit', '1')
            self.assertEqual(rc, 0)
            page = payload['pages'][0]
            self.assertEqual(page['matched'], 2)
            self.assertEqual(len(page['detail']), 1)
            self.assertEqual(page['detail'][0]['name'], 'sw-core-1')
            self.assertEqual(page['detail'][0]['PinX'], '3')
            self.assertEqual(page['detail'][0]['text'], 'LAB-SW-1')

    def test_verify_passes_when_kept_page_unchanged_after_adding_page(self):
        with tempfile.TemporaryDirectory() as td:
            base_rels = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>'
            keep_page = {'id': '0', 'name': 'Keep', 'shapes': [{'id': '1', 'name': 'node-a', 'text': 'A'}], 'rels': base_rels}
            before, after = Path(td) / 'before.vsdx', Path(td) / 'after.vsdx'
            _build_vsdx(before, [keep_page])
            _build_vsdx(after, [keep_page, {'id': '4', 'name': 'Added', 'shapes': [{'id': '2', 'name': 'node-b', 'text': 'B'}]}])

            rc, payload = self._run_cli('verify', '--before', str(before), '--after', str(after), '--keep', 'Keep')
            self.assertEqual(rc, 0)
            entry = payload['unchanged_pages'][0]
            self.assertTrue(entry['preserved'])
            self.assertTrue(entry['id_equal'])
            self.assertTrue(entry['xml_equal'])
            self.assertTrue(entry['relationships_equal'])
            self.assertEqual(len(payload['after_sha256']), 64)

    def test_verify_fails_on_xml_change_rels_change_or_missing_page(self):
        with tempfile.TemporaryDirectory() as td:
            rels_a = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>'
            rels_b = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="r1" Target="x"/></Relationships>'
            before, after = Path(td) / 'before.vsdx', Path(td) / 'after.vsdx'
            _build_vsdx(before, [
                {'id': '0', 'name': 'XmlChanged', 'shapes': [{'id': '1', 'name': 'n1', 'text': 'old'}], 'rels': rels_a},
                {'id': '1', 'name': 'RelsChanged', 'shapes': [], 'rels': rels_a},
                {'id': '2', 'name': 'Removed', 'shapes': []},
            ])
            _build_vsdx(after, [
                {'id': '0', 'name': 'XmlChanged', 'shapes': [{'id': '1', 'name': 'n1', 'text': 'new'}], 'rels': rels_a},
                {'id': '1', 'name': 'RelsChanged', 'shapes': [], 'rels': rels_b},
            ])

            rc, payload = self._run_cli(
                'verify', '--before', str(before), '--after', str(after),
                '--keep', 'XmlChanged', '--keep', 'RelsChanged', '--keep', 'Removed',
            )
            self.assertEqual(rc, 2)
            by_name = {item['name']: item for item in payload['unchanged_pages']}
            self.assertFalse(by_name['XmlChanged']['preserved'])
            self.assertFalse(by_name['XmlChanged']['xml_equal'])
            self.assertTrue(by_name['XmlChanged']['relationships_equal'])
            self.assertFalse(by_name['RelsChanged']['preserved'])
            self.assertTrue(by_name['RelsChanged']['xml_equal'])
            self.assertFalse(by_name['RelsChanged']['relationships_equal'])
            self.assertFalse(by_name['Removed']['preserved'])
            self.assertEqual(by_name['Removed']['reason'], 'page missing')


if __name__ == '__main__':
    unittest.main()
