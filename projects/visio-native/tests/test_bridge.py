"""Cross-platform unit tests for the sanitized IP/TLS Visio bridge."""
import argparse
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
RELAY_PATH = ROOT / 'bridge' / 'mac_relay.py'
spec = importlib.util.spec_from_file_location('visio_mac_relay', RELAY_PATH)
mac_relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mac_relay)


class _FakeConn:
    def __init__(self, peer_ip, chunks):
        self.peer_ip = peer_ip
        self.chunks = list(chunks)
        self.closed = False
        self.timeouts = []

    def settimeout(self, value):
        self.timeouts.append(value)

    def close(self):
        self.closed = True

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


class _FakeTLS:
    def __init__(self, chunks):
        self._chunks = list(chunks)
        self.sent = []
        self.timeouts = []

    def settimeout(self, value):
        self.timeouts.append(value)

    def recv(self, size):
        if not self._chunks:
            return b''
        chunk = self._chunks.pop(0)
        if len(chunk) > size:
            self._chunks.insert(0, chunk[size:])
            return chunk[:size]
        return chunk

    def sendall(self, data):
        self.sent.append(data)

    def fileno(self):
        return -1

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class _FakeListener:
    def __init__(self, accepts, ticket_path, on_accept=None):
        self._accepts = list(accepts)
        self._ticket_path = ticket_path
        self._on_accept = on_accept
        self.closed = False
        self.bound = None
        self.backlog = None

    def bind(self, addr):
        self.bound = addr

    def listen(self, backlog):
        self.backlog = backlog

    def getsockname(self):
        return (self.bound[0], 45678)

    def settimeout(self, value):
        pass

    def accept(self):
        conn, peer = self._accepts.pop(0)
        if self._on_accept and self._ticket_path.exists():
            self._on_accept(conn, peer, self._ticket_path)
        return conn, peer

    def close(self):
        self.closed = True

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


class _ImmediateThread:
    def __init__(self, target, daemon=True):
        self._target = target

    def start(self):
        self._target()


class VisioBridgeTests(unittest.TestCase):
    def test_private_address_accepts_rfc1918(self):
        for addr in ('10.0.0.1', '172.16.0.1', '172.31.255.254', '192.168.1.10'):
            self.assertEqual(mac_relay.private_address(addr), addr)

    def test_private_address_rejects_public_loopback_link_local_and_ipv6(self):
        for bad in ('8.8.8.8', '127.0.0.1', '169.254.1.1', '172.32.0.1', '::1', 'not-an-ip'):
            with self.assertRaises((argparse.ArgumentTypeError, ValueError)):
                mac_relay.private_address(bad)

    def test_relay_drops_unexpected_peer_then_authenticates_and_cleans_ticket(self):
        with tempfile.TemporaryDirectory() as td:
            ticket_path = Path(td) / 'connect.json'
            bad_conn = _FakeConn('10.99.99.99', [])
            good_conn = _FakeConn('10.0.0.2', [])
            seen_ticket = {}

            def fill_expected_token(conn, peer, tpath):
                if peer[0] == '10.0.0.2':
                    data = json.loads(tpath.read_text(encoding='utf-8'))
                    seen_ticket.update(data)
                    conn.chunks = [(data['token'] + '\n').encode('ascii'), b'hello-mcp', b'']

            listener = _FakeListener(
                [(bad_conn, ('10.99.99.99', 50001)), (good_conn, ('10.0.0.2', 50002))],
                ticket_path,
                on_accept=fill_expected_token,
            )

            class _FakeSSLContext:
                minimum_version = None
                def load_cert_chain(self, cert, key): pass
                def wrap_socket(self, conn, server_side=True):
                    return _FakeTLS(conn.chunks)

            def fake_openssl(cmd, **kwargs):
                Path(cmd[cmd.index('-keyout') + 1]).write_text('KEY', encoding='utf-8')
                Path(cmd[cmd.index('-out') + 1]).write_text('CERT', encoding='utf-8')

            out_buf = io.BytesIO()
            fake_stdout = types.SimpleNamespace(buffer=out_buf)
            args = argparse.Namespace(bind='10.0.0.1', peer='10.0.0.2', ticket=ticket_path, wait=30)

            with patch.object(mac_relay.subprocess, 'run', side_effect=fake_openssl), \
                 patch.object(mac_relay.ssl, 'SSLContext', return_value=_FakeSSLContext()), \
                 patch.object(mac_relay.ssl, 'PEM_cert_to_DER_cert', return_value=b'der-cert'), \
                 patch.object(mac_relay.socket, 'socket', return_value=listener), \
                 patch.object(mac_relay.threading, 'Thread', _ImmediateThread), \
                 patch.object(mac_relay.os, 'read', return_value=b''), \
                 patch.object(mac_relay, 'sys', types.SimpleNamespace(
                     stdin=types.SimpleNamespace(fileno=lambda: 0),
                     stdout=fake_stdout,
                     stderr=io.StringIO(),
                 )):
                mac_relay.relay(args)

            self.assertTrue(bad_conn.closed)
            self.assertEqual(listener.backlog, 4)
            self.assertEqual(seen_ticket['host'], '10.0.0.1')
            self.assertEqual(seen_ticket['port'], 45678)
            self.assertEqual(out_buf.getvalue(), b'hello-mcp')
            self.assertFalse(ticket_path.exists())

    def test_relay_rejects_wrong_token_and_cleans_ticket(self):
        with tempfile.TemporaryDirectory() as td:
            ticket_path = Path(td) / 'connect.json'
            conn = _FakeConn('10.0.0.2', [b'0' * 64 + b'\n'])
            listener = _FakeListener([(conn, ('10.0.0.2', 50002))], ticket_path)

            class _FakeSSLContext:
                minimum_version = None
                def load_cert_chain(self, cert, key): pass
                def wrap_socket(self, conn, server_side=True):
                    return _FakeTLS(conn.chunks)

            def fake_openssl(cmd, **kwargs):
                Path(cmd[cmd.index('-keyout') + 1]).write_text('KEY', encoding='utf-8')
                Path(cmd[cmd.index('-out') + 1]).write_text('CERT', encoding='utf-8')

            args = argparse.Namespace(bind='10.0.0.1', peer='10.0.0.2', ticket=ticket_path, wait=30)
            with patch.object(mac_relay.subprocess, 'run', side_effect=fake_openssl), \
                 patch.object(mac_relay.ssl, 'SSLContext', return_value=_FakeSSLContext()), \
                 patch.object(mac_relay.ssl, 'PEM_cert_to_DER_cert', return_value=b'der-cert'), \
                 patch.object(mac_relay.socket, 'socket', return_value=listener):
                with self.assertRaisesRegex(ValueError, 'session authentication failed'):
                    mac_relay.relay(args)

            self.assertFalse(ticket_path.exists())

    def test_connect_cmd_uses_generic_defaults_and_overrides(self):
        content = (ROOT / 'bridge' / 'connect.cmd').read_text(encoding='utf-8')
        for marker in ('VISIO_BRIDGE_BASE', r'%LOCALAPPDATA%\VisioBridge',
                       'VISIO_BRIDGE_DOTNET', 'VISIO_BRIDGE_PEER', 'VISIO_BRIDGE_MCP'):
            self.assertIn(marker, content)

    def test_package_contains_no_private_or_project_leaks(self):
        forbidden = (
            'ec' + 'com',
            'device_delivery_' + 'agent',
            '10.211.' + '55.',
            '/Users/' + 'dylan_l',
        )
        for path in ROOT.rglob('*'):
            if not path.is_file() or '__pycache__' in path.parts or path.suffix == '.pyc':
                continue
            text = path.read_text(encoding='utf-8', errors='ignore').lower()
            for needle in forbidden:
                self.assertNotIn(needle.lower(), text, f'Leak marker {needle!r} found in {path}')


if __name__ == '__main__':
    unittest.main()
