from concurrent.futures import ThreadPoolExecutor
import hmac
import json
from pathlib import Path
import secrets
import socket
import tempfile
import unittest

import accounts
import control
from mac_server import read_exact


class LanAccountTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def request(self, credential, action=b"L", book=None, grant=None):
        client, server = socket.socketpair()
        with client, server, ThreadPoolExecutor(1) as pool:
            client.settimeout(2)
            server.settimeout(2)
            task = pool.submit(accounts.handle, self.root, server, read_exact)
            if grant is None:
                client.sendall(b"P" + credential)
            else:
                client.sendall(b"D" + grant[:32])
                challenge = read_exact(client, 32)
                proof = hmac.digest(grant[32:], b"rustdesk-lan-login-v1" + challenge + credential, "sha256")
                client.sendall(credential + proof)
            if read_exact(client, 1) == b"N":
                return None
            client.sendall(action)
            if book is not None:
                data = json.dumps(book).encode()
                client.sendall(len(data).to_bytes(4, "big") + data)
            task.result()
            return json.loads(read_exact(client, int.from_bytes(read_exact(client, 4), "big")))

    def test_same_ip_devices_have_private_accounts_and_address_books(self):
        first, second = secrets.token_bytes(32), secrets.token_bytes(32)
        self.assertIsNone(self.request(first))
        for device in (first, second):
            accounts.enroll(self.root, device, "10.0.0.1")
        self.assertNotEqual(self.request(first)["name"], self.request(second)["name"])
        book = {"tags": ["办公室"]}
        self.request(first, b"S", book)
        self.assertEqual(self.request(first, b"G"), book)
        self.assertEqual(self.request(second, b"G"), {})

    def test_control_grant_requires_proof_and_revocation_ends_login(self):
        device, grant = secrets.token_bytes(32), secrets.token_bytes(64)
        path = control.enroll(self.root, grant, "10.0.0.1")
        self.assertIsNone(self.request(device, grant=grant[:32] + secrets.token_bytes(32)))
        self.assertIsNotNone(self.request(device, grant=grant))
        self.assertIsNone(self.request(secrets.token_bytes(32), grant=grant))
        control.remove(path)
        self.assertIsNone(self.request(device, grant=grant))
        self.assertIsNone(self.request(device))
