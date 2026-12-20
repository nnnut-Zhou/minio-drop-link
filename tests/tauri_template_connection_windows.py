"""Run the production Engine::test_connection with pinned Windows mc and fake S3."""
import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path, PurePosixPath
import subprocess
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit
from zipfile import ZipFile

MC_SHA256 = "c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157"
CASES = {"exists-fixture", "denied-fixture", "generic404-fixture", "stall-fixture"}
TEST = "engine::tests::pinned_mc_tests_connection_against_read_only_loopback"


class Fixture(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, download=False):
        super().__init__(("127.0.0.1", 0), Handler)
        self.download = download
        self.rows = []
        self.lock = threading.Lock()
        self.release_stall = threading.Event()

    def record(self, row):
        with self.lock:
            self.rows.append(row)

    @property
    def origin(self):
        return f"http://127.0.0.1:{self.server_port}"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass  # Never store Authorization, raw URLs or remote details.

    def reply(self, code, body=b"", **headers):
        try:
            self.send_response(code)
            for key, value in headers.items():
                self.send_header(key.replace("_", "-"), value)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if body and self.command != "HEAD":
                self.wfile.write(body)
        except OSError:
            pass  # expected after the locally stalled test is killed

    def probe(self):
        url = urlsplit(self.path)
        bucket = url.path.strip("/")
        location = self.command == "GET" and set(parse_qs(url.query, keep_blank_values=True)) == {"location"}
        expected = bucket in CASES and (self.command == "HEAD" and not url.query or location)
        self.server.record((self.command, bucket if bucket in CASES else "unexpected", expected))
        if self.server.download or not expected:
            return self.reply(405)
        if bucket == "stall-fixture":
            self.server.release_stall.wait(12)
            self.close_connection = True
            return
        if bucket == "generic404-fixture":
            return self.reply(404)  # no S3 evidence; often a proxy or wrong endpoint
        if bucket == "denied-fixture":
            return self.reply(
                403, b"<Error><Code>AccessDenied</Code><Message>Access Denied.</Message></Error>",
                Content_Type="application/xml", x_amz_error_code="AccessDenied",
            )
        if location:
            return self.reply(
                200, b'<LocationConstraint xmlns="http://s3.amazonaws.com/doc/2006-03-01/">us-east-1</LocationConstraint>',
                Content_Type="application/xml",
            )
        self.reply(200, x_amz_bucket_region="us-east-1")

    do_HEAD = probe
    do_GET = probe

    def write_declined(self):
        self.server.record((self.command, "write-rejected", False))
        self.reply(405)

    do_PUT = do_POST = do_DELETE = do_PATCH = do_COPY = write_declined


def fixture_mc(archive, dest):
    with ZipFile(archive) as package:
        matches = [entry for entry in package.infolist()
                   if PurePosixPath(entry.filename).name.casefold() == "mc.exe" and not entry.is_dir()]
        if len(matches) != 1 or not 1 <= matches[0].file_size <= 128 * 1024 * 1024:
            raise RuntimeError("portable ZIP must contain exactly one bounded mc.exe")
        data = package.read(matches[0])
    if hashlib.sha256(data).hexdigest() != MC_SHA256:
        raise RuntimeError("portable ZIP does not contain the pinned official mc.exe")
    dest.write_bytes(data)


def run_test(manifest, env):
    argv = ["cargo", "test", "--release", "--locked", "--manifest-path", str(manifest),
            "--bin", "MinioDropLink", "--features", "custom-protocol", TEST,
            "--", "--exact", "--ignored", "--nocapture"]
    proc = subprocess.Popen(argv, env=env, creationflags=subprocess.CREATE_NEW_PROCESS_GROUP)
    try:
        code = proc.wait(timeout=800)
    except BaseException:
        if proc.poll() is None:
            subprocess.run(["taskkill.exe", "/PID", str(proc.pid), "/T", "/F"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15, check=False)
        raise
    if code:
        raise RuntimeError(f"isolated native connection test failed (cargo exit {code})")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--portable-zip", type=Path, required=True)
    cli.add_argument("--manifest-path", type=Path, default=Path("src-tauri/Cargo.toml"))
    args = cli.parse_args()
    if os.name != "nt":
        cli.error("use the native Windows runner")
    with tempfile.TemporaryDirectory(prefix="mdl-native-conn-") as temp, \
            Fixture() as upload, Fixture(download=True) as download:
        binary = Path(temp) / "mc.exe"
        fixture_mc(args.portable_zip, binary)
        env = os.environ.copy()
        env.update(MDL_CONN_MC=str(binary), MDL_CONN_UPLOAD=upload.origin, MDL_CONN_DOWNLOAD=download.origin)
        threads = [threading.Thread(target=f.serve_forever, daemon=True) for f in (upload, download)]
        for worker in threads:
            worker.start()
        try:
            run_test(args.manifest_path.resolve(), env)
        finally:
            for f in (upload, download):
                f.release_stall.set()
                f.shutdown()
            for worker in threads:
                worker.join()
        assert upload.rows and all(x[2] for x in upload.rows), f"unexpected request types: {upload.rows!r}"
        assert {row[1] for row in upload.rows} == CASES, f"not all configured buckets were probed: {upload.rows!r}"
        assert not download.rows, "connection test contacted the dedicated download endpoint"
    print("PASS: exact bundled mc, localhost synthetic HEAD/location only, no write or download requests.")


if __name__ == "__main__":
    main()
