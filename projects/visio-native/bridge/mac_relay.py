"""One authenticated Windows Visio MCP session on a Mac host-only interface."""
import argparse
import hashlib
import hmac
import ipaddress
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time


def private_address(value):
    ip = ipaddress.IPv4Address(value)
    if not any(ip in ipaddress.IPv4Network(block) for block in
               ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')):
        raise argparse.ArgumentTypeError('use the private IPv4 address of the VM network')
    return str(ip)


def _publish_ticket(ticket_path, ticket):
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            dir=ticket_path.parent, mode='w', encoding='utf-8', delete=False
        ) as tmp:
            tmp_path = Path(tmp.name)
            json.dump(ticket, tmp)
            tmp.flush()
        os.link(tmp_path, ticket_path)
    finally:
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)


def relay(args):
    if args.wait <= 0:
        raise ValueError('--wait must be positive')
    with tempfile.TemporaryDirectory() as directory, socket.socket() as listener:
        cert, key = (Path(directory) / name for name in ('cert.pem', 'key.pem'))
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-subj', '/CN=VisioRelay', '-days', '1', '-keyout', str(key),
                        '-out', str(cert)], check=True, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(cert, key)
        listener.bind((args.bind, 0))
        listener.listen(4)
        fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).hexdigest()
        token = secrets.token_hex(32)
        ticket = dict(host=args.bind, port=listener.getsockname()[1], cert=fingerprint,
                      token=token, expires=int(time.time()) + args.wait)
        # Publish only a complete ticket, without replacing another session.
        _publish_ticket(args.ticket, ticket)
        ticket_pending = True
        deadline = time.monotonic() + args.wait
        try:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError('timed out waiting for expected Visio MCP peer')
                listener.settimeout(remaining)
                conn, peer = listener.accept()
                if peer[0] != args.peer:
                    conn.close()
                    continue
                with conn:
                    conn.settimeout(15)
                    with context.wrap_socket(conn, server_side=True) as tls:
                        expected = (token + '\n').encode()
                        received = bytearray()
                        while len(received) < len(expected):
                            part = tls.recv(len(expected) - len(received))
                            if not part:
                                break
                            received.extend(part)
                        if not hmac.compare_digest(received, expected):
                            raise ValueError('session authentication failed')
                        listener.close()
                        args.ticket.unlink(missing_ok=True)
                        ticket_pending = False
                        tls.settimeout(None)
                        print(f'Visio MCP TLS peer {peer[0]}, local {args.bind}', file=sys.stderr, flush=True)

                        def send_input():
                            try:
                                while chunk := os.read(sys.stdin.fileno(), 65536):
                                    tls.sendall(chunk)
                            except OSError:
                                pass
                            finally:
                                try:
                                    conn_fd = socket.socket(fileno=os.dup(tls.fileno()))
                                    with conn_fd:
                                        conn_fd.shutdown(socket.SHUT_RDWR)
                                except OSError:
                                    pass

                        threading.Thread(target=send_input, daemon=True).start()
                        while chunk := tls.recv(65536):
                            sys.stdout.buffer.write(chunk)
                            sys.stdout.buffer.flush()
                        return
        finally:
            if ticket_pending:
                args.ticket.unlink(missing_ok=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bind', type=private_address, required=True)
    parser.add_argument('--peer', type=private_address, required=True)
    parser.add_argument('--ticket', type=Path, required=True)
    parser.add_argument('--wait', type=int, default=120)

    def stop(signum, frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, stop)
    try:
        relay(parser.parse_args())
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
