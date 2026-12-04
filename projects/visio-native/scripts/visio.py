#!/usr/bin/env python3
"""Compact local VSDX inspection and Parallels/Visio COM transport. Stdlib only."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import posixpath
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile

V = '{http://schemas.microsoft.com/office/visio/2012/main}'
R = '{http://schemas.openxmlformats.org/officeDocument/2006/relationships}'


def emit(value):
    print(json.dumps(value, ensure_ascii=False, separators=(',', ':')))


def literal(value):
    return "'" + str(value).replace("'", "''") + "'"


def pages(z):
    rels = ET.fromstring(z.read('visio/pages/_rels/pages.xml.rels'))
    targets = {r.get('Id'): posixpath.normpath(posixpath.join('visio/pages', r.get('Target'))) for r in rels}
    result = []
    for p in ET.fromstring(z.read('visio/pages/pages.xml')):
        if p.tag != V + 'Page':
            continue
        result.append({'name': p.get('Name'), 'id': p.get('ID'),
                       'part': targets[p.find(V + 'Rel').get(R + 'id')]})
    return result


def inspect(args):
    with zipfile.ZipFile(args.file) as z:
        items = pages(z)
        for p in items:
            root = ET.fromstring(z.read(p['part']))
            shapes = root.find(V + 'Shapes')
            p['shapes'] = len(shapes) if shapes is not None else 0
            if args.page == p['name']:
                detail = []
                for s in shapes if shapes is not None else []:
                    if args.name and args.name not in (s.get('NameU') or ''):
                        continue
                    cells = {c.get('N'): c.get('V') for c in s.findall(V + 'Cell')
                             if c.get('N') in ('PinX', 'PinY', 'Width', 'Height')}
                    t = s.find(V + 'Text')
                    detail.append({'id': s.get('ID'), 'name': s.get('NameU'), **cells,
                                   'text': ''.join(t.itertext())[:160] if t is not None else ''})
                p['detail'] = detail[:args.limit]
                p['matched'] = len(detail)
        emit({'pages': items})


def verify(args):
    results = []
    with zipfile.ZipFile(args.before) as a, zipfile.ZipFile(args.after) as b:
        before, after = {p['name']: p for p in pages(a)}, {p['name']: p for p in pages(b)}
        for name in args.keep:
            if name not in before or name not in after:
                results.append({'name': name, 'preserved': False, 'reason': 'page missing'})
                continue
            old, new = before[name], after[name]
            def relationship(z, part):
                path = posixpath.join(posixpath.dirname(part), '_rels', posixpath.basename(part) + '.rels')
                return z.read(path) if path in z.namelist() else b''
            same_id = old['id'] == new['id']
            same_xml = a.read(old['part']) == b.read(new['part'])
            same_rels = relationship(a, old['part']) == relationship(b, new['part'])
            results.append({'name': name, 'preserved': same_id and same_xml and same_rels,
                            'id_equal': same_id, 'xml_equal': same_xml, 'relationships_equal': same_rels})
    emit({'unchanged_pages': results, 'after_sha256': hashlib.sha256(Path(args.after).read_bytes()).hexdigest()})
    return 0 if all(p['preserved'] for p in results) else 2


PRELUDE = r"""$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$OutputEncoding=New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding=$OutputEncoding
"""
APP = r"""$ownedApp=$false
try{$app=[Runtime.InteropServices.Marshal]::GetActiveObject('Visio.Application')}
catch{$app=New-Object -ComObject Visio.Application;$ownedApp=$true}
"""


def guest_document(file):
    return APP + "$path=" + literal(file) + r"""
$doc=$null;$openedHere=$false
foreach($d in $app.Documents){if($d.FullName -eq $path){$doc=$d;break}}
if($null -eq $doc){try{$doc=$app.Documents.OpenEx($path,66);$openedHere=$true}
catch{if($ownedApp){$null=$app.Quit()};throw}}
"""


CLOSE_DOCUMENT = """
}finally{try{if($openedHere){$null=$doc.Close()}}finally{if($ownedApp){$null=$app.Quit()}}}
"""


def decode(raw):
    try:
        return raw.decode('utf-8-sig')
    except UnicodeDecodeError:
        return raw.decode('gb18030', errors='replace')


def run_guest(args, source, cleanup_grace=0):
    encoded = base64.b64encode((PRELUDE + source).encode('utf-16le')).decode()
    launcher = ['cmd.exe', '/c'] if cleanup_grace else []
    cmd = ['prlctl', 'exec', args.vm, '--current-user', *launcher,
           'powershell.exe', '-NoProfile', '-EncodedCommand', encoded]
    try:
        result = subprocess.run(cmd, capture_output=True, timeout=args.timeout + cleanup_grace)
    except subprocess.TimeoutExpired:
        emit({'error': 'guest timeout; state may have changed; inspect before retry'})
        return 124
    stdout, stderr = decode(result.stdout), decode(result.stderr)
    if stdout.strip():
        print(stdout.strip())
    if stderr.lstrip().startswith('#< CLIXML'):
        try:
            tree = ET.fromstring(stderr[stderr.index('<Objs'):])
            messages = [e.text or '' for e in tree if e.get('S') in ('Error', 'Warning')]
            stderr = '\n'.join(messages).replace('_x000D__x000A_', '\n')
        except ET.ParseError:
            pass
    if stderr.strip():
        print(stderr.strip(), file=sys.stderr)
    return result.returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('inspect'); p.add_argument('file'); p.add_argument('--page'); p.add_argument('--name'); p.add_argument('--limit', type=int, default=30)
    p = sub.add_parser('verify'); p.add_argument('--before', required=True); p.add_argument('--after', required=True); p.add_argument('--keep', action='append', required=True)
    for name in ('probe', 'masters', 'render', 'run'):
        p = sub.add_parser(name); p.add_argument('--vm', required=True); p.add_argument('--timeout', type=int, default=120)
        if name in ('masters', 'render'):
            p.add_argument('--file', required=True)
        if name == 'masters':
            p.add_argument('--match', required=True); p.add_argument('--limit', type=int, default=12)
        if name == 'render':
            p.add_argument('--page', action='append', required=True); p.add_argument('--out', required=True)
            p.add_argument('--guest-helper', help='Guest path to render-copy.ps1 for a custom shared folder')
            p.add_argument('--saved-copy', action='store_true',
                           help='Render the saved VSDX in a private supervised Visio process')
        if name == 'run':
            p.add_argument('--script', required=True); p.add_argument('--guest-script', required=True)
    args = parser.parse_args()
    if args.command == 'inspect':
        inspect(args); return 0
    if args.command == 'verify':
        return verify(args)
    if args.command == 'probe':
        source = r"""$app=$null
try{$app=[Runtime.InteropServices.Marshal]::GetActiveObject('Visio.Application')}catch{}
$docs=@();if($null -ne $app){$docs=@($app.Documents|ForEach-Object{[pscustomobject]@{Name=$_.Name;Path=$_.FullName;Saved=[bool]$_.Saved}})}
[pscustomobject]@{VisioRunning=($null -ne $app);Documents=$docs;Drives=@(Get-PSDrive -PSProvider FileSystem|Select-Object Name,Root,DisplayRoot)}|ConvertTo-Json -Depth 5 -Compress
"""
    elif args.command == 'masters':
        source = guest_document(args.file) + '$pattern=' + literal(args.match) + ';$limit=' + str(max(1, min(args.limit, 100))) + r"""
try{$matches=@($doc.Masters|Where-Object{$_.Name -match $pattern -or $_.NameU -match $pattern});[pscustomobject]@{Matched=$matches.Count;Masters=@($matches|Select-Object -First $limit|ForEach-Object{[pscustomobject]@{ID=$_.ID;Name=$_.Name;NameU=$_.NameU}})}|ConvertTo-Json -Depth 4 -Compress
""" + CLOSE_DOCUMENT
    elif args.command == 'render':
        if args.timeout < 1 or args.timeout > 2147483:
            parser.error('render timeout must be between 1 and 2147483 seconds')
        saved_vsdx = Path(args.file).suffix.lower() == '.vsdx'
        if args.saved_copy and not saved_vsdx:
            parser.error('--saved-copy requires a VSDX file')
        options = ('$out=' + literal(args.out) + ';$names=@('
                   + ','.join(literal(x) for x in args.page) + ')\n')
        live_export = r"""
$null=[IO.Directory]::CreateDirectory($out);$results=@()
foreach($name in $names){
    $p=$doc.Pages.Item($name);$safe=($p.Name -replace '[<>:"/\\|?*]','_');$base=Join-Path $out $safe
    $null=$p.Export($base+'.png');$null=$p.Export($base+'.svg')
    $results+=[pscustomobject]@{Page=$p.Name;PNG=($base+'.png');SVG=($base+'.svg')}
}
$results|ConvertTo-Json -Compress
"""
        if saved_vsdx:
            source = options + '$path=' + literal(args.file) + '\n'
            source += '$savedCopyOnly=' + ('$true' if args.saved_copy else '$false') + '\n'
            source += '$seconds=' + str(args.timeout) + '\n'
            helper = Path(__file__).resolve().with_name('render-copy.ps1')
            source += '$expected=' + literal(hashlib.sha256(helper.read_bytes()).hexdigest()) + '\n'
            if args.guest_helper:
                source += '$candidates=@(' + literal(args.guest_helper) + ')\n'
            else:
                try:
                    relative = helper.relative_to(Path.home()).as_posix().replace('/', chr(92))
                except ValueError:
                    # A package on a separately mounted share can be mapped at its root.
                    relative = 'skills/visio-native/scripts/render-copy.ps1'.replace('/', chr(92))
                source += '$relative=' + literal(relative) + '\n'
                source += r"""
$candidates=@([IO.Path]::Combine([IO.Path]::GetPathRoot($path),$relative))
$candidates+=@(Get-PSDrive -PSProvider FileSystem | ForEach-Object {[IO.Path]::Combine($_.Root,$relative)})
$candidates+=[IO.Path]::Combine('\\Mac\Home',$relative)
"""
            source += r"""
foreach($candidate in $candidates){
    if([IO.File]::Exists($candidate) -and (Get-FileHash -LiteralPath $candidate).Hash -eq $expected){
        & ([scriptblock]::Create([IO.File]::ReadAllText($candidate,[Text.Encoding]::UTF8)))
        return
    }
}
throw 'Matching render-copy.ps1 not found on the guest. Specify --guest-helper.'
"""
            return run_guest(args, source, cleanup_grace=45)
        source = guest_document(args.file) + options + 'try{\n' + live_export + CLOSE_DOCUMENT
    else:
        digest = hashlib.sha256(Path(args.script).read_bytes()).hexdigest()
        source = '$job=' + literal(args.guest_script) + ';$expected=' + literal(digest) + r"""
$actual=(Get-FileHash -LiteralPath $job -Algorithm SHA256).Hash
if($actual -ne $expected){throw 'Shared job hash mismatch; no job executed'}
& ([ScriptBlock]::Create([IO.File]::ReadAllText($job,[Text.Encoding]::UTF8)))
"""
    return run_guest(args, source)


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, KeyError, ValueError, zipfile.BadZipFile, ET.ParseError) as error:
        print(str(error), file=sys.stderr)
        raise SystemExit(1)
