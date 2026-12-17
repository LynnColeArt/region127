import base64
import io
import json
import os
import unittest
import zipfile
from support import Server


def code_archive(padding):
    """A valid stored ZIP whose total size is about `padding` bytes."""
    archive = io.BytesIO()
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_STORED) as z:
        z.writestr("main.py", "pass")
        z.writestr("pad", bytes(padding))
    return base64.b64encode(archive.getvalue()).decode()


class Limits(unittest.TestCase):
    def test_store_limit_is_configurable_and_can_be_disabled(self):
        with Server(flags=["-store-limit-mb", "1", "-max-entries", "100"]) as server:
            code = dict(ZipFile=code_archive(1400 * 1024))
            server.request("POST", "/2015-03-31/functions", json_body("packed", code), status=503)
        with Server(flags=["-store-limit-mb", "0", "-max-entries", "0"]) as server:
            server.request("PUT", "/bucket")
            body = os.urandom(2 * 1024 * 1024)
            # Durable S3 bodies map from s3-objects and leave the heap.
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

    def test_disk_storage_maps_other_service_values(self):
        with Server(flags=["-disk-storage"], persistent=True) as server:
            code = dict(ZipFile=code_archive(2 * 1024 * 1024))
            server.request("POST", "/2015-03-31/functions", json_body("packed", code), status=201)
            folder = os.path.join(server.tmp.name, ".s3-blobs")
            self.assertEqual(len(os.listdir(folder)), 1)
            server.request("DELETE", "/2015-03-31/functions/packed", status=(200, 204))
            self.assertEqual(os.listdir(folder), [])
            # Durable S3 bodies live in s3-objects and are removed on update.
            objects = os.path.join(server.tmp.name, "s3-objects")
            server.request("PUT", "/bucket")
            server.request("PUT", "/bucket/large", os.urandom(2 * 1024 * 1024))
            self.assertEqual(len(os.listdir(objects)), 1)
            server.request("PUT", "/bucket/large", b"small")
            server.request("DELETE", "/bucket/large", status=204)
            self.assertEqual(os.listdir(objects), [])


def json_body(name, code):
    import json
    doc = dict(FunctionName=name, Runtime="floci/echo", Handler="main.handler", Code=code)
    return json.dumps(doc).encode()
