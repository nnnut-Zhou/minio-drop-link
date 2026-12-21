"""Exercise the pinned Windows mc through the Rust engine, using only localhost."""

import argparse
import hashlib
import io
import os
import pathlib
import re
import subprocess
import threading
import time
from http.server import ThreadingHTTPServer
from urllib.parse import unquote, urlsplit

from s3_loopback_fixture import S3


MC_SHA256 = "c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157"
BODY_SIZE = 10 * 1024 * 1024
WIRE_LIMIT = BODY_SIZE + 1024 * 1024
BODY_BLOCK = bytes((i * 29 + 7) % 251 for i in range(65536))
EXPECTED_OBJECTS = (
    re.compile(r"/test-bucket/fixture/[0-9a-f]{32}/合成 源\.bin"),
    re.compile(r"/second-fixture/other-prefix/[0-9a-f]{32}/另一份 源\.bin"),
)


def exact(stream, count, sleep=False):
    """Read bounded chunks to induce genuine transfer progress."""
    if not 0 <= count <= WIRE_LIMIT:
        raise ValueError("unexpected fixture body length")
    result = bytearray()
    while len(result) < count:
        part = stream.read(min(count - len(result), 65536))
        if not part:
            raise ValueError("incomplete fixture body")
        result.extend(part)
        if sleep:
            time.sleep(0.035)
    return bytes(result)


def chunked(stream, sleep=False):
    """Decode HTTP chunks or S3 aws-chunked frames, including an optional trailer."""
    result = bytearray()
    for _ in range(8192):
        line = stream.readline(513)
        if not line.endswith(b"\r\n") or len(line) > 512:
            raise ValueError("malformed fixture frame")
        size = line[:-2].split(b";", 1)[0]
        if not re.fullmatch(rb"[0-9a-fA-F]{1,8}", size):
            raise ValueError("malformed fixture chunk size")
        count = int(size, 16)
        if not count:
            for _ in range(32):
                trailer = stream.readline(4097)
                if trailer == b"\r\n":
                    return bytes(result)
                if not trailer.endswith(b"\r\n") or len(trailer) > 4096:
                    break
            raise ValueError("malformed fixture trailer")
        if len(result) + count > WIRE_LIMIT:
            raise ValueError("unexpected fixture body size")
        result.extend(exact(stream, count, sleep))
        if exact(stream, 2) != b"\r\n":
            raise ValueError("malformed fixture delimiter")
    raise ValueError("too many fixture frames")


class ByteCheckingS3(S3):
    objects = {}
    received = {}
    failures = []
    puts = []
    active = 0
    peak = 0
    lock = threading.Lock()

    def do_HEAD(self):
        if urlsplit(self.path).path.rstrip("/") == "/second-fixture":
            self._reply(200, headers={"x-amz-bucket-region": "us-east-1"})
        else:
            super().do_HEAD()

    def do_PUT(self):
        path = unquote(urlsplit(self.path).path)
        cls = type(self)
        with self.lock:
            cls.active += 1
            cls.peak = max(cls.peak, cls.active)
        try:
            if not any(expected.fullmatch(path) for expected in EXPECTED_OBJECTS):
                raise ValueError("unexpected object key")
            if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
                payload = chunked(self.rfile, sleep=True)
            else:
                payload = exact(self.rfile, int(self.headers.get("Content-Length", "-1")), sleep=True)
            # mc may send the body with AWS streaming-signature framing. This is fixture
            # decoding, not validation or modification of any signatures.
            is_aws_framed = "aws-chunked" in self.headers.get("Content-Encoding", "").lower()
            if not is_aws_framed and len(payload) != BODY_SIZE:
                is_aws_framed = self.headers.get("x-amz-content-sha256", "").startswith("STREAMING-")
            if is_aws_framed:
                framed = io.BytesIO(payload)
                payload = chunked(framed)
                if framed.read(1):
                    raise ValueError("unexpected data after fixture body")
            if len(payload) != BODY_SIZE:
                raise ValueError("unexpected synthetic object length")
            value = hashlib.sha256(payload).hexdigest()
            with self.lock:
                self.puts.append(path)
                self.received[path] = value
                self.objects[path] = (len(payload), None)
            self._reply(200, headers={"ETag": '"' + hashlib.md5(payload, usedforsecurity=False).hexdigest() + '"'})
        except (OSError, ValueError) as ex:
            with self.lock:
                self.failures.append(str(ex))
            self.close_connection = True
            self._error("InvalidRequest", 400)
        finally:
            with self.lock:
                cls.active -= 1


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--mc", type=pathlib.Path, required=True, help="pinned Windows mc.exe from the verified bundle")
    ap.add_argument("--manifest-path", type=pathlib.Path, default=pathlib.Path("src-tauri/Cargo.toml"))
    args = ap.parse_args()
    if os.name != "nt":
        ap.error("the native Rust process fixture needs Windows")
    mc = args.mc.resolve(strict=True)
    if mc.name.lower() != "mc.exe" or hashlib.sha256(mc.read_bytes()).hexdigest() != MC_SHA256:
        ap.error("expected the pinned Windows mc.exe and matching SHA-256")
    want = hashlib.sha256(BODY_BLOCK * 160).hexdigest()
    with ThreadingHTTPServer(("127.0.0.1", 0), ByteCheckingS3) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = os.environ.copy()
            env.update(MDL_TEST_MC_PATH=str(mc), MDL_TEST_LOOPBACK_URL=f"http://127.0.0.1:{server.server_port}")
            subprocess.run([
                "cargo", "test", "--release", "--locked", "--manifest-path", str(args.manifest_path), "--bin", "MinioDropLink", "--features", "custom-protocol",
                "engine::tests::pinned_mc_uploads_synthetic_bytes_over_loopback", "--", "--exact", "--ignored", "--nocapture"
            ], env=env, check=True, timeout=720)
        finally:
            server.shutdown()
            worker.join()
    assert not ByteCheckingS3.failures, f"loopback HTTP fixture failed: {ByteCheckingS3.failures!r}"
    assert len(ByteCheckingS3.puts) == 2, "expected exactly two uploads to the local emulator"
    assert ByteCheckingS3.peak == 1, "uploads must not overlap"
    assert all(pattern.fullmatch(path) for pattern, path in zip(EXPECTED_OBJECTS, ByteCheckingS3.puts)), \
        "the second submit did not keep its own bucket/prefix or arrive after the first"
    assert all(ByteCheckingS3.received[path] == want for path in ByteCheckingS3.puts), \
        "cp completed but the bytes do not match the original local fixture"
    print("PASS: independent S3 fixture checked two serial uploads, 20 MiB total, and both Unicode keys in their expected buckets.")


if __name__ == "__main__":
    main()
