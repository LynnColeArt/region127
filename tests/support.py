"""Isolated HTTP server and wire helpers for tests shared with Flocigo."""
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.parse
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
DEFAULT = ROOT / "zig-out/bin/region127"
# While tests/parity.py runs the shared suite, the environment variable is
# set for both legs. Tests must read it at runtime (never import time, because
# parity.py imports this module before the first leg starts) and use it to
# omit request rows that legitimately diverge between the Flocigo reference
# and the Zig extensions; both legs skip them symmetrically.
TARGETS = dict(ddb="DynamoDB_20120810", eventbridge="AWSEvents", kinesis="Kinesis_20131202",
               sfn="AWSStepFunctions", s3vectors="S3Vectors", logs="Logs_20140328",
               metrics="GraniteServiceVersion20100801")
requires_local_runtimes = unittest.skipUnless(sys.platform == "linux", "Local Lambda runtimes require Linux")


class Server:
    observer = None

    def __init__(self, executable=None, flags=(), persistent=False, env=None):
        self.exe = Path(executable or os.environ.get("SERVER", DEFAULT)).resolve()
        self.tmp = tempfile.TemporaryDirectory()
        self.flags = list(flags)
        self.env = env or {}
        if persistent:
            self.flags += ["-data-dir", self.tmp.name]
        self.proc = None

    def __enter__(self):
        try:
            self.start()
        except BaseException:
            self.close()
            raise
        return self

    def start(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        self.host = f"127.0.0.1:{self.port}"
        self.log = tempfile.TemporaryFile()
        env = os.environ.copy()
        for prefix in ("REGION127_", "FLOCIZIG_"):
            env.pop(prefix + "ACCESS_KEY_ID", None)
            env.pop(prefix + "SECRET_ACCESS_KEY", None)
        self.proc = subprocess.Popen([self.exe, "-addr", self.host, *self.flags],
                                     cwd=self.tmp.name, stdout=self.log, stderr=self.log,
                                     env={**env, "AWS_REGION": "", "AWS_DEFAULT_REGION": "",
                                          "FLOCI_REGION": "", **self.env, "TMPDIR": self.tmp.name})
        for _ in range(300):
            self.check()
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=.5):
                    return
            except OSError:
                time.sleep(.01)
        raise TimeoutError(self.exe)

    def check(self):
        if self.proc.poll() is not None:
            self.log.seek(0)
            raise AssertionError(f"{self.exe.name} exited ({self.proc.returncode})\n"
                                 + self.log.read().decode(errors="replace")[-6000:])

    def stop(self):
        try:
            if self.proc:
                self.check()
        finally:
            if self.proc and self.proc.poll() is None:
                self.proc.kill()
                self.proc.wait()
            self.proc = None
            if hasattr(self, "log"):
                self.log.close()

    def close(self):
        try:
            self.stop()
        finally:
            self.tmp.cleanup()

    def __exit__(self, *exc):
        self.close()

    def request(self, method, path, body=None, headers=None, status=200, timeout=10):
        conn = http.client.HTTPConnection(self.host, timeout=timeout)
        try:
            conn.request(method, path, body, headers or {})
            r = conn.getresponse()
            data = r.read()
            if status is not None and r.status not in ((status,) if isinstance(status, int) else status):
                raise AssertionError(f"{method} {path} {headers} got {r.status}, expected {status}: {data[:600]!r}")
            if Server.observer:
                Server.observer(self.host, method, path, body, headers or {}, r, data)
            return r, data
        except OSError:
            self.check()
            raise
        finally:
            conn.close()

    def api(self, service, op, payload=None, *, status=200, error=None, headers=None, path=None):
        h = {"X-Amz-Target": TARGETS[service] + "." + op,
             "Content-Type": "application/x-amz-json-1.1" if service == "kinesis" else "application/x-amz-json-1.0"}
        h.update(headers or {})
        _, body = self.request("POST", path or f"/{service}/", json.dumps(payload or {}).encode(), h,
                               status=400 if error and status == 200 else status)
        value = json.loads(body or b"{}")
        if error and value.get("__type", "").split("#")[-1] != error:
            raise AssertionError((service, op, error, value))
        return value

    def sqs(self, action, error=None, **fields):
        _, data = self.request("POST", "/sqs/", urllib.parse.urlencode(dict(Action=action, **fields)),
                               {"Content-Type": "application/x-www-form-urlencoded"}, 400 if error else 200, 25)
        doc = ET.fromstring(data)
        for node in doc.iter():
            node.tag = node.tag.split("}")[-1]
        if error and doc.findtext(".//Code") != error:
            raise AssertionError((action, error, data))
        return doc


class Case(unittest.TestCase):
    service = None

    def setUp(self):
        self.server = self.enterContext(Server(persistent=True))

    def call(self, op, **payload):
        return self.server.api(self.service, op, payload)

    def fault(self, op, code, status=400, **payload):
        return self.server.api(self.service, op, payload, status=status, error=code)

    def request(self, *args, **kwargs):
        return self.server.request(*args, **kwargs)
