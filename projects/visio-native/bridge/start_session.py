#!/usr/bin/env python3
"""Single-command Mac stdio MCP bridge launcher for Mac + Parallels Windows Visio. Stdlib only."""
import argparse
import base64
from pathlib import Path
import signal
import subprocess
import sys
import time

RELAY_PY = Path(__file__).resolve().with_name('mac_relay.py')


def ps_literal(value: str) -> str:
    return "'" + str(value).replace("'", "''") + "'"


def build_guest_launch_ps(guest_cmd: str, guest_ticket: str, env_overrides: dict[str, str] | None = None) -> str:
    lines = ["$ErrorActionPreference='Stop'"]
    for key, val in sorted((env_overrides or {}).items()):
        if val:
            lines.append(f'$env:{key}={ps_literal(val)}')
    lines.append(f'& {ps_literal(guest_cmd)} {ps_literal(guest_ticket)}')
    lines.append('exit $LASTEXITCODE')
    return '\n'.join(lines) + '\n'


def launch_session(args):
    args.ticket.parent.mkdir(parents=True, exist_ok=True)
    args.ticket.unlink(missing_ok=True)

    relay_cmd = [
        sys.executable, '-B', str(RELAY_PY),
        '--bind', args.bind,
        '--peer', args.peer,
        '--ticket', str(args.ticket),
        '--wait', str(args.wait),
    ]
    relay_proc = subprocess.Popen(relay_cmd, stdin=sys.stdin, stdout=sys.stdout, stderr=sys.stderr)
    guest_proc = None

    def forward_signal(signum, frame):
        if relay_proc.poll() is None:
            relay_proc.terminate()
        if guest_proc is not None and guest_proc.poll() is None:
            guest_proc.terminate()
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, forward_signal)
    signal.signal(signal.SIGINT, forward_signal)

    try:
        ticket_deadline = time.monotonic() + min(15.0, float(args.wait))
        while time.monotonic() < ticket_deadline:
            if args.ticket.exists():
                break
            rc = relay_proc.poll()
            if rc is not None:
                return rc
            time.sleep(0.1)
        if not args.ticket.exists():
            raise TimeoutError(f'Bridge ticket did not appear: {args.ticket}')

        env_overrides = {
            'VISIO_BRIDGE_BASE': args.guest_base or '',
            'VISIO_BRIDGE_PEER': args.guest_peer or '',
            'VISIO_BRIDGE_DOTNET': args.guest_dotnet or '',
            'VISIO_BRIDGE_MCP': args.guest_mcp or '',
        }
        ps_code = build_guest_launch_ps(args.guest_cmd, args.guest_ticket, env_overrides)
        encoded = base64.b64encode(ps_code.encode('utf-16le')).decode()
        guest_proc = subprocess.Popen(
            ['prlctl', 'exec', args.vm, '--current-user', 'powershell.exe', '-NoProfile', '-EncodedCommand', encoded],
            stdout=sys.stderr,
            stderr=sys.stderr,
        )

        relay_rc = relay_proc.wait()
        if guest_proc.poll() is None:
            try:
                guest_proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                guest_proc.terminate()
        return relay_rc
    finally:
        if relay_proc.poll() is None:
            relay_proc.terminate()
            try:
                relay_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                relay_proc.kill()
        if guest_proc is not None and guest_proc.poll() is None:
            guest_proc.terminate()
            try:
                guest_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                guest_proc.kill()
        args.ticket.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--vm', required=True, help='Parallels VM name')
    parser.add_argument('--bind', required=True, help='Mac host-only private IPv4 address')
    parser.add_argument('--peer', required=True, help='Windows guest private IPv4 address')
    parser.add_argument('--ticket', type=Path, required=True, help='Mac path for ephemeral session ticket')
    parser.add_argument('--guest-cmd', required=True, help='Windows path to bridge/connect.cmd')
    parser.add_argument('--guest-ticket', required=True, help='Windows path to the same session ticket')
    parser.add_argument('--guest-base', help='Optional VISIO_BRIDGE_BASE override on Windows')
    parser.add_argument('--guest-peer', help='Optional VISIO_BRIDGE_PEER override on Windows')
    parser.add_argument('--guest-dotnet', help='Optional VISIO_BRIDGE_DOTNET override on Windows')
    parser.add_argument('--guest-mcp', help='Optional VISIO_BRIDGE_MCP override on Windows')
    parser.add_argument('--wait', type=int, default=120)
    args = parser.parse_args()
    return launch_session(args)


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, ValueError, TimeoutError) as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(1)
