"""Per-device grants owned by the logged-in Mac user."""
from datetime import datetime
import hashlib
import hmac
import os
import re
import secrets
import subprocess

ALPN = "rustdesk-control/1"


def directory(root):
    folder = root / "control"
    folder.mkdir(mode=0o700, exist_ok=True)
    info = folder.lstat()
    if (folder.is_symlink() or not folder.is_dir() or
            info.st_uid != os.getuid() or info.st_mode & 0o077):
        raise PermissionError("Private control directory required")
    return folder


def enroll(root, material, address):
    if len(material) != 64:
        raise ValueError("Invalid enrollment")
    grant = directory(root) / material[:32].hex()
    with grant.open("xb") as f:
        os.fchmod(f.fileno(), 0o600)
        f.write(material[32:])
    try:
        grant.with_suffix(".ip").write_text(address)
    except OSError:
        grant.unlink()
        raise
    return grant


def remove(grant):
    grant.unlink(missing_ok=True)
    grant.with_suffix(".ip").unlink(missing_ok=True)
    grant.with_suffix(".login").unlink(missing_ok=True)


def revoke(root, conn, read):
    grant = directory(root) / read(conn, 32).hex()
    challenge = secrets.token_bytes(32)
    conn.sendall(challenge)
    proof = read(conn, 32)
    if not grant.exists():
        return True
    if grant.is_symlink() or grant.stat().st_size != 32:
        return False
    expected = hmac.digest(grant.read_bytes(), b"rustdesk-revoke-v1" + challenge,
                           hashlib.sha256)
    if not hmac.compare_digest(proof, expected):
        return False
    remove(grant)
    return True


def manage(root):
    items = {}
    for grant in sorted(directory(root).iterdir()):
        if re.fullmatch("[a-f0-9]{64}\\.account", grant.name) and not grant.is_symlink():
            items[f"{grant.read_text()}   ·   仅登录   ·   lan-{grant.stem[:16]}"] = grant
            continue
        if not re.fullmatch("[a-f0-9]{64}", grant.name) or grant.is_symlink():
            continue
        created = datetime.fromtimestamp(grant.stat().st_mtime).strftime("%Y-%m-%d %H:%M")
        label = grant.with_suffix(".ip")
        ip = label.read_text() if label.is_file() else ""
        login = grant.with_suffix(".login")
        account = f"   ·   lan-{login.read_text()[:16]}" if login.is_file() else ""
        items[f"{ip}   ·   {created}   ·   {grant.name[:12]}{account}"] = grant
    script = """on run devices
    if (count of devices) is 0 then
        display dialog "没有已授权的设备。" buttons {"好"}
        return ""
    end if
    set selected to choose from list devices with title "RustDesk · 设备授权" with prompt "按配对时的 IP、授权编号或局域网账号选择设备。撤销后此授权无法再登录，关联的远控会话也会断开。" OK button name "撤销所选授权" cancel button name "取消"
    if selected is false then return ""
    return item 1 of selected
end run"""
    result = subprocess.run(["/usr/bin/osascript", "-e", script, *items],
                            check=True, capture_output=True, text=True)
    grant = items.get(result.stdout.strip())
    if grant:
        if grant.suffix == ".account":
            grant.unlink(missing_ok=True)
        else:
            remove(grant)
        subprocess.run(["/usr/bin/osascript", "-e",
                        'display dialog "已撤销该设备的授权。" buttons {"好"}'],
                       check=True)
