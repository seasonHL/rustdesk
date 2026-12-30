"""Bonjour companion for the local RustDesk OSS server. Run as the Mac user."""
import base64
import hashlib
import ipaddress
import os
from pathlib import Path
import secrets
import socket
import socketserver
import signal
import sqlite3
import ssl
import subprocess
import sys
import threading
import time

import accounts
import control

PORT = 21120
ROOT = Path.home() / "rustdesk-server" / "data"
PROMPT = threading.Lock()
next_prompt = 0.0


def approve(ip, code, desktop, account):
    # Both values come from a numeric IPv4 address or locally computed digits.
    login = "配对后该设备可自动登录自己的局域网账号。" if account else ""
    script = f'''set choice to display dialog "RustDesk · {ip}\n\n{code}\n\n仅当另一台设备显示相同数字时允许配对。{login}配对不会授予远程控制权限。" buttons {{"拒绝", "数字一致，允许"}} default button 1 cancel button 1 giving up after 60
if gave up of choice then return "no"
return "yes"'''
    if desktop:
        script = f'''set choice to display dialog "RustDesk · {ip}\n\n{code}\n\n请核对另一台设备显示的数字。{login}授权控制后，该设备以后无需输入 RustDesk 密码即可控制这台 Mac。可通过 Manage.command 随时撤销。" buttons {{"拒绝", "仅配对", "数字一致，授权控制"}} default button 1 cancel button 1 giving up after 60
if gave up of choice then return "no"
if button returned of choice is "数字一致，授权控制" then return "grant"
return "yes"'''
    result = subprocess.run(["/usr/bin/osascript", "-e", script],
                            capture_output=True, timeout=65)
    if result.returncode == 0:
        if desktop and result.stdout.strip() == b"grant":
            return b"G"
        if result.stdout.strip() == b"yes":
            return b"Y"
    return b"N"


def read_exact(sock, size):
    data = bytearray()
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError
        data.extend(chunk)
    return bytes(data)


class Pairing(socketserver.BaseRequestHandler):
    def handle(self):
        global next_prompt
        try:
            self.request.settimeout(5)
            with self.server.context.wrap_socket(self.request, server_side=True) as conn:
                key = base64.b64decode((ROOT / "id_ed25519.pub").read_text().strip(),
                                       validate=True)
                if len(key) != 32:
                    return
                identity = b"RDP1" + socket.inet_aton(conn.getsockname()[0]) + key
                conn.sendall(identity)
                command = read_exact(conn, 1)
                account = conn.selected_alpn_protocol() == accounts.ALPN
                upgraded = account or conn.selected_alpn_protocol() == control.ALPN
                if account and command == b"A":
                    accounts.handle(ROOT, conn, read_exact)
                    return
                if upgraded and command == b"R":
                    ok = control.revoke(ROOT, conn, read_exact)
                    conn.sendall(b"Y" if ok else b"N")
                    return
                desktop = upgraded and command == b"D"
                if (not desktop and command != b"P") or not PROMPT.acquire(False):
                    return
                try:
                    if time.monotonic() < next_prompt:
                        return
                    # Commit before receiving the peer's challenge so neither
                    # party can select a matching short code after seeing both.
                    nonce = secrets.token_bytes(32)
                    commitment = hashlib.sha256(identity + self.server.pin + nonce).digest()
                    conn.sendall(commitment)
                    challenge = read_exact(conn, 32)
                    conn.sendall(nonce)
                    digest = hashlib.sha256(commitment + challenge + nonce).digest()
                    code = f"{int.from_bytes(digest[:4], 'big') % 1000000:06d}"
                    next_prompt = time.monotonic() + 15
                    decision = approve(self.client_address[0], code, desktop, account)
                    conn.sendall(decision)
                finally:
                    PROMPT.release()
                if decision == b"G":
                    # No grant exists until both sides confirm and the
                    # controller saves its pairing record.
                    conn.settimeout(65)
                    material = read_exact(conn, 64)
                    control.enroll(ROOT, material, self.client_address[0])
                    conn.sendall(b"Y")
                elif account and decision == b"Y":
                    conn.settimeout(65)
                    accounts.enroll(ROOT, read_exact(conn, 32), self.client_address[0])
                    conn.sendall(b"Y")
        except (OSError, EOFError, ValueError, sqlite3.Error, subprocess.TimeoutExpired):
            return


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def verify_request(self, request, client_address):
        address = ipaddress.ip_address(client_address[0])
        return any(address in ipaddress.ip_network(block)
                   for block in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))

    def __init__(self):
        cert, key = ROOT / "pair.pem", ROOT / "pair.key"
        if not cert.exists() and not key.exists():
            subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey",
                            "rsa:3072", "-nodes", "-days", "3650",
                            "-subj", "/CN=RustDesk LAN", "-keyout", str(key),
                            "-out", str(cert)], check=True)
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.minimum_version = ssl.TLSVersion.TLSv1_2
        self.context.load_cert_chain(cert, key)
        control.directory(ROOT)
        self.context.set_alpn_protocols([accounts.ALPN, control.ALPN])
        self.pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).digest()
        super().__init__(("0.0.0.0", PORT), Pairing)


if __name__ == "__main__":
    os.umask(0o077)
    if sys.argv[1:] == ["--manage"]:
        control.manage(ROOT)
        raise SystemExit
    if not (ROOT / "id_ed25519.pub").is_file():
        raise SystemExit(f"Missing RustDesk OSS server key in {ROOT}")
    signal.signal(signal.SIGTERM, lambda *_: exit(0))
    with Server() as server:
        advert = subprocess.Popen(["/usr/bin/dns-sd", "-R", "RustDesk",
                                   "_rdpair._tcp", "local.", str(PORT)])
        try:
            server.serve_forever()
        finally:
            advert.terminate()
