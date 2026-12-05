#!/usr/bin/env python3
"""Manual end-to-end live verification suite for visio-native on Mac + Parallels Windows VM.
Not executed by unittest discover; run manually when the Windows VM is awake. Stdlib only.
"""
import argparse
import base64
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import time


def emit(value):
    print(json.dumps(value, ensure_ascii=False, separators=(',', ':')))


def decode_bytes(raw: bytes) -> str:
    try:
        return raw.decode('utf-8-sig')
    except UnicodeDecodeError:
        return raw.decode('gb18030', errors='replace')


def check_vm_running(vm_name: str) -> str:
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
    raise ValueError(f'VM not found: {vm_name}')


def run_serial(cmd, allow_retry=True):
    cp = subprocess.run(cmd, capture_output=True)
    out, err = decode_bytes(cp.stdout).strip(), decode_bytes(cp.stderr).strip()
    if allow_retry and cp.returncode == 255 and 'PrlJob_GetResult: Invalid argument' in (out + '\n' + err):
        time.sleep(2.0)
        cp = subprocess.run(cmd, capture_output=True)
        out, err = decode_bytes(cp.stdout).strip(), decode_bytes(cp.stderr).strip()
    time.sleep(1.5)
    return cp.returncode, out, err


def guest_ps(vm: str, ps_code: str):
    enc = base64.b64encode(ps_code.encode('utf-16le')).decode()
    rc, out, err = run_serial(['prlctl', 'exec', vm, '--current-user', 'powershell.exe', '-NoProfile', '-EncodedCommand', enc])
    if rc != 0:
        raise RuntimeError(f'guest powershell failed (rc={rc}): {err or out}')
    return out


def get_guest_visio_state(vm: str):
    raw = guest_ps(vm, r"""
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $OutputEncoding
$pids = @(Get-Process VISIO -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
$temps = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'visio-read-*' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
[pscustomobject]@{PIDs=$pids; TempDirs=$temps} | ConvertTo-Json -Compress
""")
    data = json.loads(raw)
    return sorted(data.get('PIDs') or []), data.get('TempDirs') or []


def resolve_guest_path(local_path: Path, guest_home_drive='Z:') -> str:
    rel = local_path.resolve().relative_to(Path.home().resolve()).as_posix().replace('/', '\\')
    return f'{guest_home_drive}\\{rel}'


def discover_private_ips(vm: str):
    raw = guest_ps(vm, r"""
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $OutputEncoding
$ips = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -ExpandProperty IPAddress)
[pscustomobject]@{IPs=$ips} | ConvertTo-Json -Compress
""")
    win_ips = json.loads(raw).get('IPs') or []
    win_ip = next((ip for ip in win_ips if ipaddress.IPv4Address(ip).is_private), None)
    if not win_ip:
        raise RuntimeError('Unable to discover private IPv4 on Windows guest')
    win_net = ipaddress.IPv4Network(f'{win_ip}/24', strict=False)

    cp = subprocess.run(['ifconfig'], capture_output=True, text=True, check=True)
    mac_candidates = re.findall(r'inet (\d+\.\d+\.\d+\.\d+)', cp.stdout)
    mac_ip = next(
        (ip for ip in mac_candidates if ip != win_ip and ipaddress.IPv4Address(ip) in win_net),
        None,
    )
    if not mac_ip:
        raise RuntimeError(f'Unable to discover matching Mac host-only IPv4 in {win_net}')
    return mac_ip, win_ip


def build_smoke_job_ps(guest_dir: str, guest_scripts_dir: str) -> str:
    return rf"""$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$nativePath = '{guest_scripts_dir}\native.ps1'
$extrasPath = '{guest_scripts_dir}\layout-extras.ps1'
. ([ScriptBlock]::Create([IO.File]::ReadAllText($nativePath, [Text.Encoding]::UTF8)))
. ([ScriptBlock]::Create([IO.File]::ReadAllText($extrasPath, [Text.Encoding]::UTF8)))

$beforePath = '{guest_dir}\before.vsdx'
$afterPath = '{guest_dir}\after.vsdx'
$backupDir = '{guest_dir}\backup'
$exportDir = '{guest_dir}\run-export'
foreach ($f in @($beforePath, $afterPath)) {{ if ([IO.File]::Exists($f)) {{ [IO.File]::Delete($f) }} }}

$app = $null
$doc = $null
try {{
    $app = Get-VisioApp -Create
    $doc = $app.Documents.Add('')
    $keep = $doc.Pages.Item(1)
    $keep.Name = 'Keep'; $keep.NameU = 'Keep'
    $null = Put-Text $keep 'keep-label' 4 4 4 .6 'Synthetic keep page' 14
    $null = $doc.SaveAs($beforePath)
    $null = $doc.Close(); $doc = $null

    [IO.File]::Copy($beforePath, $afterPath, $true)
    $doc = Open-Target $app $afterPath
    $backup = Backup-Target $doc $backupDir
    $page = Get-Page $doc 'SmokePage' -Create
    $page.PageSheet.CellsU('PageWidth').ResultIU = [double]10
    $page.PageSheet.CellsU('PageHeight').ResultIU = [double]6

    $null = Put-Zone $page 'zone-a' 0.5 0.5 9.5 5.3
    $null = Put-StackBox $page 'stack-core' 1.0 2.0 4.5 4.8 'Core Stack (Synthetic)'
    $a = Put-Text $page 'sw-core' 2.75 3.6 1.8 .6 "SW-CORE`n192.0.2.1/29" 11
    $b = Put-Text $page 'sw-edge' 7.25 2.4 1.8 .6 "SW-EDGE`n192.0.2.2/29" 11
    $null = Put-OrthoLink $page 'ortho-link' $a 1 .5 $b .5 1 (Get-CableColor '25ge-optical') 1.2
    $null = Put-FlowLink $page 'flow-out' $a 1 .8 $b .2 1 'RGB(245,124,0)'
    $null = Put-CableLegend $page 'cable-legend' 8.0 4.4 @('25ge-optical', '10ge-optical')
    $null = Put-FlowLegend $page 'flow-legend' 8.0 1.2
    $null = Put-Table $page 'addr-table' 0.8 1.6 @(1.4, 1.8) 0.28 @('Node', 'CIDR') @(@('SW-CORE', '192.0.2.1/29'), @('SW-EDGE', '192.0.2.2/29'))
    $exports = Export-Page $page $exportDir
    $null = $doc.Save()
    [pscustomobject]@{{Before=$beforePath; After=$afterPath; Backup=$backup; Pages=$doc.Pages.Count; Exports=$exports}} | ConvertTo-Json -Depth 4 -Compress
}} finally {{
    if ($null -ne $doc -and $doc.Saved) {{ try {{ $null = $doc.Close() }} catch {{}} }}
    if ($null -ne $app -and $app.Documents.Count -eq 0) {{ try {{ $null = $app.Quit() }} catch {{}} }}
}}
"""


def build_add_page_job_ps(guest_dir: str, guest_scripts_dir: str) -> str:
    return rf"""$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. ([ScriptBlock]::Create([IO.File]::ReadAllText('{guest_scripts_dir}\native.ps1', [Text.Encoding]::UTF8)))
$app = $null
$doc = $null
try {{
    $app = Get-VisioApp -Create
    $doc = Open-Target $app '{guest_dir}\after2.vsdx'
    $p = Get-Page $doc 'SmokePage2' -Create
    $null = Put-Text $p 'smoke2-label' 4 4 4 .5 'Added second smoke page' 12
    $null = $doc.Save()
    [pscustomobject]@{{Pages=$doc.Pages.Count; Saved=[bool]$doc.Saved}} | ConvertTo-Json -Compress
}} finally {{
    if ($null -ne $doc -and $doc.Saved) {{ try {{ $null = $doc.Close() }} catch {{}} }}
    if ($null -ne $app -and $app.Documents.Count -eq 0) {{ try {{ $null = $app.Quit() }} catch {{}} }}
}}
"""


def run_bridge_smoke(args, skill_dir: Path, work_dir: Path, baseline_pids):
    mac_ip, win_ip = (args.mac_ip, args.win_ip) if (args.mac_ip and args.win_ip) else discover_private_ips(args.vm)
    guest_build_ps1 = resolve_guest_path(skill_dir / 'bridge' / 'build-peer.ps1')
    guest_connect_cmd = resolve_guest_path(skill_dir / 'bridge' / 'connect.cmd')

    base_expr = f"'{args.guest_base}'" if args.guest_base else "Join-Path $env:LOCALAPPDATA 'VisioBridge'"
    build_raw = guest_ps(args.vm, rf"""
$ErrorActionPreference = 'Stop'
$env:VISIO_BRIDGE_BASE = {base_expr}
$outDir = Join-Path $env:TEMP 'visio-peer-smoke'
if (Test-Path $outDir) {{ Remove-Item $outDir -Recurse -Force }}
& '{guest_build_ps1}' -OutputDir $outDir
""")
    build_info = json.loads(build_raw)
    assert not (skill_dir / 'bridge' / 'obj').exists(), 'build-peer.ps1 polluted bridge/obj'

    session_dir = work_dir / 'bridge-session'
    session_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(session_dir, 0o700)
    ticket_path = session_dir / 'connect.json'
    ticket_path.unlink(missing_ok=True)
    guest_ticket = resolve_guest_path(ticket_path)

    relay_proc = subprocess.Popen(
        [sys.executable, '-B', str(skill_dir / 'bridge' / 'mac_relay.py'),
         '--bind', mac_ip, '--peer', win_ip, '--ticket', str(ticket_path), '--wait', '60'],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    guest_proc = None
    try:
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline and not ticket_path.exists():
            if relay_proc.poll() is not None:
                raise RuntimeError(decode_bytes(relay_proc.stderr.read()))
            time.sleep(0.1)
        assert ticket_path.exists(), 'Ticket did not appear'
        ticket = json.loads(ticket_path.read_text(encoding='utf-8'))

        # Unexpected peer drop test
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind((mac_ip, 0))
            s.settimeout(3.0)
            s.connect((ticket['host'], ticket['port']))
        time.sleep(0.4)
        assert relay_proc.poll() is None and ticket_path.exists()

        launch_ps = rf"""
$ErrorActionPreference = 'Stop'
$env:VISIO_BRIDGE_BASE = {base_expr}
$env:VISIO_BRIDGE_PEER = '{build_info["BuiltDLL"]}'
& '{guest_connect_cmd}' '{guest_ticket}'
exit $LASTEXITCODE
"""
        enc = base64.b64encode(launch_ps.encode('utf-16le')).decode()
        guest_proc = subprocess.Popen(
            ['prlctl', 'exec', args.vm, '--current-user', 'powershell.exe', '-NoProfile', '-EncodedCommand', enc],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )

        init_req = json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize',
                               'params': {'protocolVersion': '2024-11-05', 'capabilities': {},
                                          'clientInfo': {'name': 'live-smoke', 'version': '1.0'}}}) + '\n'
        relay_proc.stdin.write(init_req.encode('utf-8'))
        relay_proc.stdin.flush()
        init_resp = json.loads(relay_proc.stdout.readline().decode('utf-8'))
        assert 'serverInfo' in init_resp.get('result', {})
        assert not ticket_path.exists()

        notif = json.dumps({'jsonrpc': '2.0', 'method': 'notifications/initialized'}) + '\n'
        list_req = json.dumps({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list', 'params': {}}) + '\n'
        relay_proc.stdin.write((notif + list_req).encode('utf-8'))
        relay_proc.stdin.flush()
        list_resp = json.loads(relay_proc.stdout.readline().decode('utf-8'))
        tools = [t['name'] for t in list_resp.get('result', {}).get('tools', [])]
        assert len(tools) > 0

        relay_proc.stdin.close()
        assert relay_proc.wait(timeout=20) == 0
        guest_proc.communicate(timeout=20)
        return {'mac_ip': mac_ip, 'win_ip': win_ip, 'tools_count': len(tools), 'unexpected_peer_dropped': True}
    finally:
        if relay_proc.poll() is None:
            relay_proc.terminate()
            relay_proc.wait(timeout=5)
        if guest_proc is not None and guest_proc.poll() is None:
            guest_proc.terminate()
            guest_proc.wait(timeout=5)
        ticket_path.unlink(missing_ok=True)
        time.sleep(1.0)
        guest_ps(args.vm, r"$d=Join-Path $env:TEMP 'visio-peer-smoke'; if(Test-Path $d){Remove-Item $d -Recurse -Force}")
        final_pids, _ = get_guest_visio_state(args.vm)
        assert final_pids == baseline_pids


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--vm', required=True)
    parser.add_argument('--skill-dir', type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument('--work-dir', type=Path)
    parser.add_argument('--guest-work-root')
    parser.add_argument('--with-bridge', action='store_true')
    parser.add_argument('--mac-ip')
    parser.add_argument('--win-ip')
    parser.add_argument('--guest-base', help='Optional VISIO_BRIDGE_BASE override on Windows')
    parser.add_argument('--keep-artifacts', action='store_true')
    args = parser.parse_args()

    status = check_vm_running(args.vm)
    if status != 'running':
        emit({'status': 'SKIPPED_VM_NOT_RUNNING', 'vm': args.vm, 'vm_status': status, 'note': 'Not auto-waking VM'})
        return 3

    skill_dir = args.skill_dir.resolve()
    work_dir = (args.work_dir or (Path.home() / f'.visio-native-smoke-{int(time.time())}')).resolve()
    work_dir.mkdir(parents=True, exist_ok=True)
    guest_dir = args.guest_work_root or resolve_guest_path(work_dir)
    guest_scripts_dir = resolve_guest_path(skill_dir / 'scripts')
    visio_py = str(skill_dir / 'scripts' / 'visio.py')
    slice_py = str(skill_dir / 'scripts' / 'slice_png.py')

    try:
        baseline_pids, _ = get_guest_visio_state(args.vm)
        job1 = work_dir / 'smoke_job.ps1'
        job1.write_text(build_smoke_job_ps(guest_dir, guest_scripts_dir), encoding='utf-8')
        rc, out, err = run_serial(['python3', '-B', visio_py, 'run', '--vm', args.vm,
                                   '--script', str(job1), '--guest-script', f'{guest_dir}\\smoke_job.ps1'])
        assert rc == 0, f'smoke_job failed: {err or out}'

        shutil.copy2(work_dir / 'after.vsdx', work_dir / 'after2.vsdx')
        job2 = work_dir / 'add_page.ps1'
        job2.write_text(build_add_page_job_ps(guest_dir, guest_scripts_dir), encoding='utf-8')
        rc, out, err = run_serial(['python3', '-B', visio_py, 'run', '--vm', args.vm,
                                   '--script', str(job2), '--guest-script', f'{guest_dir}\\add_page.ps1'])
        assert rc == 0, f'add_page failed: {err or out}'

        ver = subprocess.run(['python3', '-B', visio_py, 'verify', '--before', str(work_dir / 'after.vsdx'),
                              '--after', str(work_dir / 'after2.vsdx'), '--keep', 'Keep'],
                             capture_output=True, text=True, check=True)
        assert json.loads(ver.stdout)['unchanged_pages'][0]['preserved'] is True

        sha_before = hashlib.sha256((work_dir / 'after2.vsdx').read_bytes()).hexdigest()
        rc_ok, out_ok, err_ok = run_serial([
            'python3', '-B', visio_py, 'render', '--saved-copy', '--vm', args.vm,
            '--file', f'{guest_dir}\\after2.vsdx', '--page', 'SmokePage', '--out', f'{guest_dir}\\render-ok',
        ])
        assert rc_ok == 0, err_ok or out_ok
        rc_bad, _, err_bad = run_serial([
            'python3', '-B', visio_py, 'render', '--saved-copy', '--vm', args.vm,
            '--file', f'{guest_dir}\\after2.vsdx', '--page', 'NoSuchPage', '--out', f'{guest_dir}\\render-bad',
        ])
        assert rc_bad != 0 and 'NoSuchPage' in err_bad and not (work_dir / 'render-bad').exists()
        rc_to, out_to, _ = run_serial([
            'python3', '-B', visio_py, 'render', '--saved-copy', '--timeout', '1', '--vm', args.vm,
            '--file', f'{guest_dir}\\after2.vsdx', '--page', 'SmokePage', '--out', f'{guest_dir}\\render-to',
        ])
        assert rc_to == 124 and json.loads(out_to).get('error') == 'Private Visio read timed out'
        assert hashlib.sha256((work_dir / 'after2.vsdx').read_bytes()).hexdigest() == sha_before

        subprocess.run(['python3', '-B', slice_py, 'shapes', '--vsdx', str(work_dir / 'after2.vsdx'),
                        '--page', 'SmokePage', '--png', str(work_dir / 'render-ok' / 'SmokePage.png'),
                        '--out', str(work_dir / 'slices-shapes'), '--match', 'sw-core'], check=True)
        subprocess.run(['python3', '-B', slice_py, 'grid', '--png', str(work_dir / 'render-ok' / 'SmokePage.png'),
                        '--out', str(work_dir / 'slices-grid'), '--cols', '2', '--rows', '1'], check=True)

        final_pids, final_temps = get_guest_visio_state(args.vm)
        assert final_pids == baseline_pids and not final_temps

        summary = {'status': 'PASS', 'vm': args.vm, 'baseline_pids': baseline_pids, 'com_ok': True}
        if args.with_bridge:
            summary['bridge'] = run_bridge_smoke(args, skill_dir, work_dir, baseline_pids)
        emit(summary)
        return 0
    finally:
        if not args.keep_artifacts:
            shutil.rmtree(work_dir, ignore_errors=True)


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, ValueError, AssertionError, RuntimeError, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(1)
