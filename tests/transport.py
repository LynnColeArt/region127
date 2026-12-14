"""HTTP framing, connection lifetimes, and persistent request boundaries."""
from contextlib import closing
import http.client
import os
import selectors
import socket
import subprocess
import time
import unittest
from support import DEFAULT, Server

HOST = b"Host: localhost\r\n"
PUT = b"PUT /samples/file HTTP/1.1\r\n" + HOST
CHUNKED = PUT + b"Transfer-Encoding: chunked\r\n\r\n"
LIMIT = 16 * 1024 * 1024


class Listener(unittest.TestCase):
    program = os.getenv("SERVER", DEFAULT)

    def test_help_and_options(self):
        help_text = subprocess.check_output([self.program, "--help"], stderr=subprocess.STDOUT, timeout=5)
        self.assertIn(b"Usage: region127 [serve] [options]", help_text)
        self.assertIn(b"host access", help_text)
        self.assertEqual(help_text, subprocess.check_output([self.program, "serve", "--help"],
                                                            stderr=subprocess.STDOUT, timeout=5))
        result = subprocess.run([self.program, "serve", "serve"], capture_output=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        for option, value in (("-addr", "0.0.0.0:0"), ("-addr", "127.0.0.1:65536"),
                              ("-io-timeout-ms", "99"), ("-io-timeout-ms", "300001")):
            with self.subTest(option=option, value=value):
                result = subprocess.run([self.program, option, value], capture_output=True, timeout=5)
                self.assertNotEqual(result.returncode, 0)

    def test_invalid_fixture_pairs(self):
        for env, error in [
            ({"REGION127_ACCESS_KEY_ID": "new", "FLOCIZIG_SECRET_ACCESS_KEY": "old"}, "IncompleteFixtureCredentials"),
            ({"REGION127_SECRET_ACCESS_KEY": "new", "FLOCIZIG_ACCESS_KEY_ID": "old",
              "FLOCIZIG_SECRET_ACCESS_KEY": "old"}, "IncompleteFixtureCredentials"),
            ({"REGION127_ACCESS_KEY_ID": "", "REGION127_SECRET_ACCESS_KEY": "new"}, "InvalidFixtureCredentials"),
        ]:
            with self.subTest(keys=sorted(env)):
                result = subprocess.run([self.program, "serve", "-addr", "127.0.0.1:0", "-verify-signatures"],
                                        capture_output=True, timeout=5, env=env)
                self.assertEqual(result.returncode, 1)
                self.assertIn(error.encode(), result.stderr)

    def test_ephemeral_port(self):
        with subprocess.Popen([self.program, "serve", "-addr", "127.0.0.1:0"], stderr=subprocess.PIPE) as proc:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(proc.stderr, selectors.EVENT_READ)
                    self.assertTrue(selector.select(5))
                line = proc.stderr.readline().decode().strip()
                self.assertTrue(line.startswith("region127 listening on "), line)
                address = line.split()[-1]
                self.assertRegex(address, r"^127\.0\.0\.1:[1-9][0-9]*$")
                with closing(http.client.HTTPConnection(address, timeout=3)) as conn:
                    conn.request("PUT", "/example")
                    with conn.getresponse() as res:
                        self.assertEqual(res.status, 200)
            finally:
                proc.terminate()


class Transport(unittest.TestCase):
    def start(self, *args):
        self.s = self.enterContext(Server(flags=args))
        self.s.request("PUT", "/samples")

    def connect(self):
        return socket.create_connection(("127.0.0.1", self.s.port), timeout=5)

    def test_pipelining(self):
        self.start()
        pipeline = [
            (PUT + b"\r\n", 200),
            (b"POST /ddb/ HTTP/1.1\r\n" + HOST + b"\r\n", 400),
            (PUT + b"Content-Length: 3\r\n\r\nfoo", 200),
            (CHUNKED + b"2;c=1\r\nhe\r\n3\r\nllo\r\n0\r\nx-extra: ok\r\n\r\n", 200),
            (b"GET /samples/file HTTP/1.1\r\n" + HOST + b"Connection: close\r\n\r\n", 200),
        ]
        with self.connect() as sock:
            sock.sendall(b"".join(r for r, _ in pipeline))
            with sock.makefile("rb") as fp:
                for _, status in pipeline:
                    self.assertIn(f" {status} ".encode(), fp.readline())
                    headers = http.client.parse_headers(fp)
                    payload = fp.read(int(headers["Content-Length"]))
                self.assertEqual(payload, b"hello")
                self.assertEqual(fp.read(1), b"")

    def test_fragmented_data_and_continue(self):
        self.start()
        for head, payload in [(b"Content-Length: 4", b"a\0cd"),
                              (b"Transfer-Encoding: chunked", b"4\r\na\0cd\r\n0\r\n\r\n")]:
            with self.connect() as sock:
                sock.sendall(PUT + head + b"\r\nExpect: 100-continue\r\n\r\n")
                with sock.makefile("rb") as fp:
                    self.assertEqual(fp.readline(), b"HTTP/1.1 100 Continue\r\n")
                    self.assertEqual(fp.readline(), b"\r\n")
                    for byte in payload:
                        sock.sendall(bytes([byte]))
                    self.assertIn(b" 200 ", fp.readline())
                self.assertEqual(self.s.request("GET", "/samples/file")[1], b"a\0cd")

    def test_reuse(self):
        self.start()
        with closing(http.client.HTTPConnection(self.s.host, timeout=2)) as c:
            c.connect()
            first = c.sock
            for n in [0, 1, 16384, 32767, 1024, 0, 20481, 1]:
                data = b"x" * n
                c.request("PUT", "/samples/key", data, {"Content-Encoding": "custom"})
                with c.getresponse() as r:
                    self.assertEqual(r.status, 200)
                    r.read()
                c.request("GET", "/samples/key")
                with c.getresponse() as r:
                    self.assertEqual(r.getheader("Content-Encoding"), "custom")
                    self.assertEqual(r.read(), data)
                self.assertIs(first, c.sock)

    def test_invalid_framing(self):
        self.start()
        cases = [
            (PUT + b"Content-Length: 1\r\nContent-Length: 1\r\n\r\nx", 400),
            (PUT + b"Content-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 400),
            (PUT + b"Content-Length: +1\r\n\r\nx", 400),
            (PUT + b"Expect: unknown\r\n\r\n", 417),
            (PUT + b"Transfer-Encoding: gzip\r\n\r\n", 400),
            (PUT + HOST + b"\r\n", 400),
            (b"GET /samples% HTTP/1.1\r\n" + HOST + b"\r\n", 400),
            (b"GET /samples%0 HTTP/1.1\r\n" + HOST + b"\r\n", 400),
            (b"GET /samples%XX HTTP/1.1\r\n" + HOST + b"\r\n", 400),
            (PUT + b"Bogus\r\n\r\n", 400),
            (PUT + b"X Header: value\r\n\r\n", 400),
            (PUT + b"X-Header: a\x00b\r\n\r\n", 400),
            (b"GET / HTTP/1.1\r\n" + HOST + b"Content-Length: 1\r\n\r\nx", 400),
            (CHUNKED + b"none\r\n", 400),
            (CHUNKED + b"3\r\naaaXX", 400),
            (CHUNKED + b"0\r\nContent-Length: 0\r\n\r\n", 400),
            (CHUNKED + b"FFFFFFFFFFFFFFFF\r\n", 413),
            (CHUNKED + b"2\r\nok\r\nffffff\r\n", 413),
        ]
        for payload, status in cases:
            with self.subTest(payload=payload), self.connect() as sock:
                sock.sendall(payload)
                sock.shutdown(socket.SHUT_WR)
                with sock.makefile("rb") as fp:
                    self.assertIn(f" {status} ".encode(), fp.readline())
                    self.assertEqual(http.client.parse_headers(fp)["Connection"], "close")
                    self.assertEqual(fp.read(1), b"")
                self.s.check()
        self.s.request("GET", "/samples/file", status=404)

    def test_exact_body_limit(self):
        self.start()
        payload = b"x" * LIMIT
        self.s.request("PUT", "/samples/file", payload)
        self.s.request("PUT", "/samples/file", iter([payload[:50], payload[50:]]))
        self.assertEqual(self.s.request("GET", "/samples/file")[1], payload)

    def test_stalled_readers_release_capacity(self):
        self.start("-io-timeout-ms", "200")
        sockets = [self.enterContext(self.connect()) for _ in range(64)]
        for i, sock in enumerate(sockets):
            if i % 2:
                sock.sendall(PUT + b"Content-Length: 4\r\n\r\nx")
        self.s.request("GET", "/", timeout=3)
        for sock in sockets:
            try:
                self.assertEqual(sock.recv(1), b"")
            except ConnectionResetError:
                pass
        self.s.request("GET", "/samples/file", status=404)

    def test_long_poll_is_not_an_idle_socket(self):
        self.start("-io-timeout-ms", "100")
        url = self.s.sqs("CreateQueue", QueueName="work").findtext(".//QueueUrl")
        start = time.monotonic()
        result = self.s.sqs("ReceiveMessage", QueueUrl=url, WaitTimeSeconds=1)
        self.assertGreater(time.monotonic() - start, .8)
        self.assertFalse(result.findall(".//Message"))


if __name__ == "__main__":
    unittest.main()
