#!/usr/bin/env python3
"""VSDX-guided PNG cropper and overlapping grid slicer using macOS sips. Stdlib only."""
import argparse
import json
import math
from pathlib import Path
import posixpath
import re
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile

V = '{http://schemas.microsoft.com/office/visio/2012/main}'
R = '{http://schemas.openxmlformats.org/officeDocument/2006/relationships}'
PNG_MAGIC = b'\x89PNG\r\n\x1a\n'


def emit(value):
    print(json.dumps(value, ensure_ascii=False, separators=(',', ':')))


def png_dimensions(png_path: Path):
    with png_path.open('rb') as fh:
        header = fh.read(24)
    if len(header) < 24 or header[:8] != PNG_MAGIC or header[12:16] != b'IHDR':
        raise ValueError(f'Invalid PNG file: {png_path}')
    width, height = struct.unpack('>II', header[16:24])
    if width <= 0 or height <= 0:
        raise ValueError(f'Invalid PNG dimensions in {png_path}: {width}x{height}')
    return width, height


def cell_value(shape_el: ET.Element, cell_name: str, ns: str = V) -> str | None:
    """读取 Visio <Cell> 值：优先返回非空 V，否则回退到有效公式 F（忽略占位符）。"""
    for cell in shape_el.findall(ns + 'Cell'):
        if cell.get('N') != cell_name:
            continue
        val = cell.get('V')
        if val not in (None, ''):
            return val
        formula = cell.get('F')
        if formula not in (None, '', 'No Formula', 'Inh'):
            return formula
    return None


def is_one_d_connector(shape_el: ET.Element, ns: str = V) -> bool:
    """识别 Visio 1-D 连接线：优先检查 BeginX/EndX 单元格，并兼容 OneD 与 ObjType 属性。"""
    if cell_value(shape_el, 'BeginX', ns) is not None and cell_value(shape_el, 'EndX', ns) is not None:
        return True
    if shape_el.get('OneD') == '1' or cell_value(shape_el, 'OneD', ns) == '1':
        return True
    return cell_value(shape_el, 'ObjType', ns) == '2'


def _safe_filename(name: str) -> str:
    cleaned = re.sub(r'[<>:"/\\|?*\s]+', '_', name.strip())
    return cleaned.strip('_') or 'slice'


def _collect_shapes(shapes_el, out):
    if shapes_el is None:
        return
    for s in shapes_el.findall(V + 'Shape'):
        cells = {}
        for name_cell in ('PinX', 'PinY', 'Width', 'Height'):
            val = cell_value(s, name_cell, V)
            if val is not None:
                cells[name_cell] = val
        t = s.find(V + 'Text')
        text = ''.join(t.itertext()).strip() if t is not None else ''
        if len(cells) == 4:
            try:
                out.append({
                    'id': s.get('ID') or '',
                    'name': s.get('NameU') or s.get('Name') or '',
                    'text': text,
                    'pin_x': float(cells['PinX']),
                    'pin_y': float(cells['PinY']),
                    'width': float(cells['Width']),
                    'height': float(cells['Height']),
                })
            except ValueError:
                pass
        nested = s.find(V + 'Shapes')
        if nested is not None:
            _collect_shapes(nested, out)


def load_vsdx_page(vsdx_path: Path, page_name: str):
    with zipfile.ZipFile(vsdx_path) as zf:
        rels = ET.fromstring(zf.read('visio/pages/_rels/pages.xml.rels'))
        targets = {}
        for r in rels:
            raw_t = r.get('Target') or ''
            if raw_t.startswith('/'):
                targets[r.get('Id')] = posixpath.normpath(raw_t.lstrip('/'))
            else:
                targets[r.get('Id')] = posixpath.normpath(posixpath.join('visio/pages', raw_t))
        target_page = None
        for p in ET.fromstring(zf.read('visio/pages/pages.xml')):
            if p.tag != V + 'Page':
                continue
            if p.get('Name') == page_name or p.get('NameU') == page_name:
                target_page = p
                break
        if target_page is None:
            raise ValueError(f'Page not found in VSDX: {page_name}')

        ps = target_page.find(V + 'PageSheet')
        raw_w = cell_value(ps, 'PageWidth', V) if ps is not None else None
        raw_h = cell_value(ps, 'PageHeight', V) if ps is not None else None
        try:
            if raw_w is None or raw_h is None:
                raise ValueError('missing PageWidth/PageHeight')
            page_w = float(raw_w)
            page_h = float(raw_h)
        except ValueError as exc:
            raise ValueError(f'PageSheet missing valid PageWidth/PageHeight for {page_name}') from exc
        if page_w <= 0 or page_h <= 0:
            raise ValueError(f'Non-positive page dimensions for {page_name}: {page_w}x{page_h}')

        rid = target_page.find(V + 'Rel').get(R + 'id')
        root = ET.fromstring(zf.read(targets[rid]))
        shapes = []
        _collect_shapes(root.find(V + 'Shapes'), shapes)
        return page_w, page_h, shapes


def _run_sips_crop(png_path: Path, out_path: Path, x: int, y: int, width: int, height: int):
    out_path.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            'sips',
            '--cropToHeightWidth', str(height), str(width),
            '--cropOffset', str(y), str(x),
            str(png_path),
            '--out', str(out_path),
        ],
        check=True,
        capture_output=True,
        text=True,
    )


def crop_shapes(args):
    img_w, img_h = png_dimensions(args.png)
    page_w, page_h, shapes = load_vsdx_page(args.vsdx, args.page)
    pattern = re.compile(args.match, re.IGNORECASE) if args.match else None

    selected = []
    for item in shapes:
        if pattern is not None:
            if not (pattern.search(item['name']) or pattern.search(item['text'])):
                continue
        elif not (item['name'] or item['text']):
            continue
        selected.append(item)

    results = []
    used_names = set()
    for item in selected[:args.limit]:
        left = max(0, min(img_w - 1, math.floor((item['pin_x'] - item['width'] / 2.0 - args.pad_inches) / page_w * img_w)))
        right = max(left + 1, min(img_w, math.ceil((item['pin_x'] + item['width'] / 2.0 + args.pad_inches) / page_w * img_w)))
        top = max(0, min(img_h - 1, math.floor((1.0 - (item['pin_y'] + item['height'] / 2.0 + args.pad_inches) / page_h) * img_h)))
        bottom = max(top + 1, min(img_h, math.ceil((1.0 - (item['pin_y'] - item['height'] / 2.0 - args.pad_inches) / page_h) * img_h)))
        crop_w = right - left
        crop_h = bottom - top

        stem = _safe_filename(item['name'] or item['text'] or f'shape_{item["id"]}')
        candidate = stem
        idx = 1
        while candidate in used_names:
            idx += 1
            candidate = f'{stem}_{idx}'
        used_names.add(candidate)
        out_file = args.out / f'{candidate}.png'
        if not args.dry_run:
            _run_sips_crop(args.png, out_file, left, top, crop_w, crop_h)
        results.append({
            'id': item['id'],
            'name': item['name'],
            'text': item['text'][:120],
            'x': left,
            'y': top,
            'width': crop_w,
            'height': crop_h,
            'file': str(out_file),
        })

    emit({
        'mode': 'shapes',
        'dry_run': args.dry_run,
        'image_size': [img_w, img_h],
        'page_size_in': [page_w, page_h],
        'matched': len(selected),
        'slices': results,
    })
    return 0


def crop_grid(args):
    if args.cols < 1 or args.rows < 1:
        raise ValueError('--cols and --rows must be >= 1')
    if not (0.0 <= args.overlap < 0.5):
        raise ValueError('--overlap must be in [0.0, 0.5)')

    img_w, img_h = png_dimensions(args.png)
    base_w = img_w / args.cols
    base_h = img_h / args.rows
    pad_x = base_w * args.overlap
    pad_y = base_h * args.overlap

    tiles = []
    for r in range(args.rows):
        for c in range(args.cols):
            left = max(0, math.floor(c * base_w - pad_x))
            right = min(img_w, math.ceil((c + 1) * base_w + pad_x))
            top = max(0, math.floor(r * base_h - pad_y))
            bottom = min(img_h, math.ceil((r + 1) * base_h + pad_y))
            crop_w = max(1, right - left)
            crop_h = max(1, bottom - top)
            out_file = args.out / f'r{r + 1}_c{c + 1}.png'
            if not args.dry_run:
                _run_sips_crop(args.png, out_file, left, top, crop_w, crop_h)
            tiles.append({
                'row': r + 1,
                'col': c + 1,
                'x': left,
                'y': top,
                'width': crop_w,
                'height': crop_h,
                'file': str(out_file),
            })

    emit({
        'mode': 'grid',
        'dry_run': args.dry_run,
        'image_size': [img_w, img_h],
        'cols': args.cols,
        'rows': args.rows,
        'overlap': args.overlap,
        'slices': tiles,
    })
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)

    p_shapes = sub.add_parser('shapes', help='Crop PNG regions around matched VSDX shapes')
    p_shapes.add_argument('--vsdx', type=Path, required=True)
    p_shapes.add_argument('--page', required=True)
    p_shapes.add_argument('--png', type=Path, required=True)
    p_shapes.add_argument('--out', type=Path, required=True)
    p_shapes.add_argument('--match')
    p_shapes.add_argument('--pad-inches', type=float, default=0.8)
    p_shapes.add_argument('--limit', type=int, default=20)
    p_shapes.add_argument('--dry-run', action='store_true')

    p_grid = sub.add_parser('grid', help='Split PNG into an overlapping grid of tiles')
    p_grid.add_argument('--png', type=Path, required=True)
    p_grid.add_argument('--out', type=Path, required=True)
    p_grid.add_argument('--cols', type=int, default=3)
    p_grid.add_argument('--rows', type=int, default=2)
    p_grid.add_argument('--overlap', type=float, default=0.15)
    p_grid.add_argument('--dry-run', action='store_true')

    args = parser.parse_args()
    if args.command == 'shapes':
        return crop_shapes(args)
    return crop_grid(args)


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, ET.ParseError, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(1)
