import os
import unittest
from support import Server


class Limits(unittest.TestCase):
    def test_store_limit_is_configurable_and_can_be_disabled(self):
        with Server(flags=["-store-limit-mb", "1", "-max-entries", "100"]) as server:
            server.request("PUT", "/bucket")
            server.request("PUT", "/bucket/too-big", b"x" * (2 * 1024 * 1024), status=503)
        with Server(flags=["-store-limit-mb", "0", "-max-entries", "0"]) as server:
            server.request("PUT", "/bucket")
            body = os.urandom(2 * 1024 * 1024)
            server.request("PUT", "/bucket/ok", body)
            _, data = server.request("GET", "/bucket/ok")
            self.assertEqual(data, body)

    def test_request_body_ceiling(self):
        with Server(flags=["-max-body-mb", "1"]) as server:
            server.request("PUT", "/bucket")
            try:
                server.request("PUT", "/bucket/too-big", b"x" * (2 * 1024 * 1024), status=413)
            except (ConnectionResetError, BrokenPipeError):
                # The server rejects the declared length before reading the body.
                pass
            server.request("GET", "/bucket")

    def test_disk_storage_uses_files_and_cleans_them_up(self):
        with Server(flags=["-disk-storage"], persistent=True) as server:
            server.request("PUT", "/bucket")
            body = os.urandom(2 * 1024 * 1024)
            server.request("PUT", "/bucket/large", body)
            folder = os.path.join(server.tmp.name, ".s3-blobs")
            files = os.listdir(folder)
            self.assertEqual(len(files), 1)
            _, data = server.request("GET", "/bucket/large")
            self.assertEqual(data, body)
            server.request("PUT", "/bucket/large", b"small")
            self.assertEqual(os.listdir(folder), [])
            server.request("PUT", "/bucket/large", body)
            server.request("DELETE", "/bucket/large", status=204)
            self.assertEqual(os.listdir(folder), [])
