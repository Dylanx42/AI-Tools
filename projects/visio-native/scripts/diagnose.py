#!/usr/bin/env python3
"""Diagnostic helpers: VM-state-aware probe retry and semantic VSDX verify diff. Stdlib only."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import posixpath
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
import zipfile

VISIO_PY = Path(__file__).resolve().with_name('visio.py')
V_NS = '{http://schemas.microsoft.com/office/visio/2012/main}'
PP0_RE = re.compile(rb'<(?:\w+:)?pp\b[^>]*\bIX=[\'"]0[\'"][^>]*/\s*>')


def cell_value(shape_el: ET.Element, cell_name: str, ns: str = V_NS):
    """Return a Visio <Cell> value, falling back to non-empty formula F when V is absent."""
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


def is_one_d_connector(shape_el: ET.Element, ns: str = V_NS) -> bool:
    """Detect Visio 1-D connectors using BeginX/EndX cells with legacy OneD/ObjType fallback."""
    if cell_value(shape_el, 'BeginX', ns) is not None and cell_value(shape_el, 'EndX', ns) is not None:
        return True
    if shape_el.get('OneD') == '1' or cell_value(shape_el, 'OneD', ns) == '1':
        return True
    return cell_value(shape_el, 'ObjType', ns) == '2'


def emit(value):
    print(json.dumps(value, ensure_ascii=False, separators=(',', ':')))


def _load_visio():
    spec = importlib.util.spec_from_file_location('visio_cli_helper', VISIO_PY)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def check_vm_status(vm_name: str) -> str:
    cp = subprocess.run(['prlctl', 'list', '-a'], capture_output=True, text=True)
    if cp.returncode != 0:
        raise RuntimeError((cp.stderr or cp.stdout).strip() or 'prlctl list -a failed')
    for line in cp.stdout.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith('UUID'):
            continue
        parts = stripped.split(None, 3)
        if len(parts) == 4 and parts[3] == vm_name:
            return parts[1].lower()
    raise ValueError(f'VM not found in prlctl list -a: {vm_name}')


def probe_retry(args):
    status = check_vm_status(args.vm)
    if status != 'running':
        emit({
            'vm': args.vm,
            'status': status,
            'probed': False,
            'note': 'VM not running; not auto-waking',
        })
        return 3

    cmd = [sys.executable, '-B', str(VISIO_PY), 'probe', '--vm', args.vm, '--timeout', str(args.timeout)]
    attempts = 0
    last_cp = None
    while attempts <= args.retries:
        attempts += 1
        last_cp = subprocess.run(cmd, capture_output=True, text=True)
        combined = (last_cp.stdout or '') + '\n' + (last_cp.stderr or '')
        if last_cp.returncode == 0:
            payload = json.loads(last_cp.stdout.strip()) if last_cp.stdout.strip() else {}
            emit({'vm': args.vm, 'status': status, 'probed': True, 'attempts': attempts, 'probe': payload})
            return 0
        if last_cp.returncode == 255 and 'PrlJob_GetResult: Invalid argument' in combined and attempts <= args.retries:
            time.sleep(args.delay)
            continue
        break

    emit({
        'vm': args.vm,
        'status': status,
        'probed': False,
        'attempts': attempts,
        'returncode': last_cp.returncode,
        'stdout': (last_cp.stdout or '').strip(),
        'stderr': (last_cp.stderr or '').strip(),
    })
    return last_cp.returncode or 1


def _shape_snapshot(xml_bytes: bytes, V: str):
    root = ET.fromstring(xml_bytes)
    shapes_el = root.find(V + 'Shapes')
    out = {}
    if shapes_el is None:
        return out
    for s in shapes_el.findall(V + 'Shape'):
        sid = s.get('ID') or ''
        name = s.get('NameU') or s.get('Name') or ''
        key = f'{sid}:{name}'
        cells = {
            name_cell: val
            for name_cell in ('PinX', 'PinY', 'Width', 'Height')
            for val in (cell_value(s, name_cell, V),)
            if val is not None
        }
        t = s.find(V + 'Text')
        text = ''.join(t.itertext()).strip() if t is not None else ''
        out[key] = {'id': sid, 'name': name, 'cells': cells, 'text': text}
    return out


def _diff_shapes(before_xml: bytes, after_xml: bytes, V: str):
    old = _shape_snapshot(before_xml, V)
    new = _shape_snapshot(after_xml, V)
    diffs = []
    for k in sorted(set(old) | set(new)):
        if k not in old:
            diffs.append({'kind': 'added', 'id': new[k]['id'], 'name': new[k]['name']})
        elif k not in new:
            diffs.append({'kind': 'removed', 'id': old[k]['id'], 'name': old[k]['name']})
        else:
            o, n = old[k], new[k]
            if o['text'] != n['text']:
                diffs.append({'kind': 'text_changed', 'id': o['id'], 'name': o['name'], 'before': o['text'], 'after': n['text']})
            if o['cells'] != n['cells']:
                diffs.append({'kind': 'geometry_changed', 'id': o['id'], 'name': o['name'], 'before': o['cells'], 'after': n['cells']})
    return diffs


def verify_diff(args):
    visio = _load_visio()
    results = []
    diagnostics = []

    with zipfile.ZipFile(args.before) as a, zipfile.ZipFile(args.after) as b:
        before_pages = {p['name']: p for p in visio.pages(a)}
        after_pages = {p['name']: p for p in visio.pages(b)}

        for name in args.keep:
            if name not in before_pages or name not in after_pages:
                results.append({'name': name, 'preserved': False, 'reason': 'page missing'})
                diagnostics.append({'name': name, 'pp0_normalization_only': False, 'shape_diffs': [{'kind': 'page_missing'}]})
                continue

            old, new = before_pages[name], after_pages[name]

            def relationship(z, part):
                rp = posixpath.join(posixpath.dirname(part), '_rels', posixpath.basename(part) + '.rels')
                return z.read(rp) if rp in z.namelist() else b''

            old_xml = a.read(old['part'])
            new_xml = b.read(new['part'])
            same_id = old['id'] == new['id']
            same_xml = old_xml == new_xml
            same_rels = relationship(a, old['part']) == relationship(b, new['part'])
            preserved = same_id and same_xml and same_rels
            results.append({
                'name': name,
                'preserved': preserved,
                'id_equal': same_id,
                'xml_equal': same_xml,
                'relationships_equal': same_rels,
            })

            if not preserved:
                norm_old = PP0_RE.sub(b'', old_xml)
                norm_new = PP0_RE.sub(b'', new_xml)
                norm_equal = norm_old == norm_new
                shape_diffs = _diff_shapes(old_xml, new_xml, visio.V)
                diagnostics.append({
                    'name': name,
                    'normalized_xml_equal': norm_equal,
                    'pp0_normalization_only': bool((not same_xml) and norm_equal and same_id and same_rels and not shape_diffs),
                    'shape_diffs': shape_diffs,
                })

    emit({
        'unchanged_pages': results,
        'diagnostics': diagnostics,
        'after_sha256': hashlib.sha256(Path(args.after).read_bytes()).hexdigest(),
    })
    return 0 if all(p['preserved'] for p in results) else 2


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)

    p_probe = sub.add_parser('probe-retry', help='Check VM running state and probe with one transient retry')
    p_probe.add_argument('--vm', required=True)
    p_probe.add_argument('--timeout', type=int, default=120)
    p_probe.add_argument('--retries', type=int, default=1)
    p_probe.add_argument('--delay', type=float, default=2.0)

    p_vdiff = sub.add_parser('verify-diff', help='Compare kept VSDX pages and diagnose XML/shape differences')
    p_vdiff.add_argument('--before', type=Path, required=True)
    p_vdiff.add_argument('--after', type=Path, required=True)
    p_vdiff.add_argument('--keep', action='append', required=True)

    args = parser.parse_args()
    if args.command == 'probe-retry':
        return probe_retry(args)
    return verify_diff(args)


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, ET.ParseError, RuntimeError) as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(1)
