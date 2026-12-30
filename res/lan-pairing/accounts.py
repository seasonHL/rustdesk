"""Device accounts on the pinned LAN pairing channel."""
from contextlib import closing
import hashlib
import hmac
import json
import os
import secrets
import socket
import sqlite3

import control

ALPN = "rustdesk-account/1"
MAX_BOOK = 2 * 1024 * 1024


def enroll(root, credential, address):
    # A pairing without desktop permission must never create a control grant.
    account = hashlib.sha256(credential).hexdigest()
    path = control.directory(root) / (account + ".account")
    path.write_text(address)


def authorized(folder, grant, nonce, credential, proof):
    path = folder / grant.hex()
    if path.is_symlink() or not path.is_file():
        return False
    info = path.stat()
    if info.st_uid != os.getuid() or info.st_mode & 0o077 or info.st_size != 32:
        return False
    expected = hmac.digest(path.read_bytes(), b"rustdesk-lan-login-v1" + nonce + credential,
                           hashlib.sha256)
    if not hmac.compare_digest(proof, expected):
        return False
    # Also bind grants issued by a pre-account helper on their first proven login.
    binding = path.with_suffix(".login")
    account = hashlib.sha256(credential).hexdigest()
    try:
        with binding.open("x") as f:
            f.write(account)
    except FileExistsError:
        return not binding.is_symlink() and binding.read_text() == account
    return True


def handle(root, conn, read):
    folder = control.directory(root)
    mode = read(conn, 1)
    if mode == b"D":
        grant = read(conn, 32)
        nonce = secrets.token_bytes(32)
        conn.sendall(nonce)
    elif mode != b"P":
        return
    credential = read(conn, 32)
    account = hashlib.sha256(credential).hexdigest()
    paired = folder / (account + ".account")
    if mode == b"D":
        allowed = authorized(folder, grant, nonce, credential, read(conn, 32))
    else:
        allowed = paired.is_file() and not paired.is_symlink()
    if not allowed:
        conn.sendall(b"N")
        return
    conn.sendall(b"Y")
    action = read(conn, 1)
    if action == b"L":
        reply = {"name": "lan-" + account[:16], "host": socket.gethostname()}
    elif action in (b"G", b"S"):
        if action == b"S":
            length = int.from_bytes(read(conn, 4), "big")
            if not 0 < length <= MAX_BOOK:
                raise ValueError("Invalid address book size")
            book = read(conn, length).decode("utf-8")
            if not isinstance(json.loads(book), dict):
                raise ValueError("Invalid address book")
        with closing(sqlite3.connect(folder / "accounts.sqlite3")) as db, db:
            db.execute("CREATE TABLE IF NOT EXISTS books (account TEXT PRIMARY KEY, book TEXT NOT NULL)")
            if action == b"S":
                db.execute("INSERT OR REPLACE INTO books VALUES (?, ?)", (account, book))
                reply = {}
            else:
                row = db.execute("SELECT book FROM books WHERE account = ?", (account,)).fetchone()
                reply = json.loads(row[0]) if row else {}
    else:
        return
    data = json.dumps(reply, ensure_ascii=False, separators=(",", ":")).encode()
    conn.sendall(len(data).to_bytes(4, "big") + data)
