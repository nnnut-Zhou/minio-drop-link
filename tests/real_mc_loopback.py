from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from email.utils import formatdate
from urllib.parse import urlsplit, parse_qs, unquote
import argparse
import hashlib
import pathlib
import subprocess
import threading
import time


class S3(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    objects = {}

    def log_message(self, *_):
        pass

    def _reply(self, status, body=b"", headers=None, length=None):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body) if length is None else length))
        for key, value in (headers or {}).items():
            self.send_header(key, str(value))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def _error(self, code, status=404):
        self._reply(status, ("<Error><Code>%s</Code><Message>loopback fixture</Message></Error>" % code).encode(),
                    {"Content-Type": "application/xml", "x-amz-error-code": code, "x-amz-bucket-region": "us-east-1"})

    def do_GET(self):
        parsed = urlsplit(self.path)
        q = parse_qs(parsed.query, keep_blank_values=True)
        if "location" in q:
            self._reply(200, b'<LocationConstraint xmlns="http://s3.amazonaws.com/doc/2006-03-01/">us-east-1</LocationConstraint>',
                        {"Content-Type": "application/xml"})
        elif "object-lock" in q:
            self._error("ObjectLockConfigurationNotFoundError")
        elif "list-type" in q or "prefix" in q or parsed.path == "/test-bucket/":
            self._reply(200, b'<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>test-bucket</Name><IsTruncated>false</IsTruncated><KeyCount>0</KeyCount></ListBucketResult>',
                        {"Content-Type": "application/xml"})
        else:
            self._error("NoSuchKey")

    def do_HEAD(self):
        path = unquote(urlsplit(self.path).path)
        if path.rstrip("/") == "/test-bucket":
            self._reply(200, headers={"x-amz-bucket-region": "us-east-1"})
        elif path in self.objects:
            size, marker = self.objects[path]
            self._reply(200, headers={"x-amz-meta-mdl-job": marker,
                                     "Last-Modified": formatdate(usegmt=True),
                                     "ETag": '"77ea0c2a31f3f019b1b127a1cc2a200a"',
                                     "Content-Type": "application/octet-stream"}, length=size)
        else:
            self._error("NoSuchKey")

    def do_PUT(self):
        path = unquote(urlsplit(self.path).path)
        raw_length = int(self.headers.get("Content-Length", "-1"))
        marker = self.headers.get("x-amz-meta-mdl-job")
        if raw_length < 0 or not marker:
            self._error("InvalidRequest", 400)
            return
        todo = raw_length
        while todo:
            b = self.rfile.read(min(todo, 65536))
            if not b:
                self.close_connection = True
                return
            todo -= len(b)
            time.sleep(.035)
        size = int(self.headers.get("x-amz-decoded-content-length", str(raw_length)))
        self.objects[path] = (size, marker)
        self._reply(200, headers={"ETag": '"77ea0c2a31f3f019b1b127a1cc2a200a"'})


def test():
    ap = argparse.ArgumentParser()
    ap.add_argument("smoke", type=pathlib.Path)
    ap.add_argument("mc", type=pathlib.Path)
    args = ap.parse_args()
    expected = "c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157"
    assert hashlib.sha256(args.mc.read_bytes()).hexdigest() == expected
    with ThreadingHTTPServer(("127.0.0.1", 0), S3) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            subprocess.run([str(args.smoke.resolve()), "--real", str(args.mc.resolve()),
                            "http://127.0.0.1:%d" % server.server_port], check=True, timeout=120)
        finally:
            server.shutdown()
            worker.join()
        assert len(S3.objects) == 1, "retry wrote duplicate objects"


if __name__ == "__main__":
    test()
