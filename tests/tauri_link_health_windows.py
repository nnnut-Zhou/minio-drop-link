"""Exercise production WinHTTP on an isolated GitHub-hosted Windows runner.

Requires the ignored Rust test link_health::tests::windows_winhttp_loopback.
The fixture never uses real credentials, customer endpoints or TLS bypass flags.
"""
import argparse
import hashlib
import http.server
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import tempfile
import threading
import uuid

PREFIX = "/field-media/surveys/"
QUERY = (
    "?response-content-type=video%2Fmp4"
    "&X-Amz-Algorithm=AWS4-HMAC-SHA256"
    "&X-Amz-Credential=synthetic%2F20261219%2Fus-east-1%2Fs3%2Faws4_request"
    "&X-Amz-Date=20261219T040510Z&X-Amz-Expires=3600"
    "&X-Amz-SignedHeaders=host&X-Amz-Signature=" + "a" * 64
)
PARTIAL = PREFIX + "%E8%88%AA%E6%8B%8D%20%2B%20100%25.mp4" + QUERY
REDIRECT = PREFIX + "redirect.mp4" + QUERY


def run_quiet(argv, cwd=None):
    result = subprocess.run(argv, cwd=cwd, capture_output=True, timeout=40)
    if result.returncode:
        raise RuntimeError(f"{Path(argv[0]).name} failed: exit {result.returncode}")


def certificates(work, openssl):
    root_name = f"MinioDropLink QA {uuid.uuid4().hex}"
    (work / "pki.cnf").write_text(
        "[req]\n"
        "distinguished_name=req_dn\n"
        "[req_dn]\n"
        "[root_ext]\n"
        "basicConstraints=critical,CA:true,pathlen:0\n"
        "keyUsage=critical,keyCertSign,cRLSign\n"
        "subjectKeyIdentifier=hash\n"
        "[leaf_ext]\n"
        "basicConstraints=critical,CA:false\n"
        "keyUsage=critical,digitalSignature,keyEncipherment\n"
        "extendedKeyUsage=serverAuth\n"
        "subjectAltName=IP:127.0.0.1\n"
        "subjectKeyIdentifier=hash\n"
        "authorityKeyIdentifier=keyid\n",
        encoding="ascii",
    )
    def gen(*args):
        run_quiet([openssl, *args], cwd=work)
    gen("req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256",
        "-days", "1", "-subj", f"/CN={root_name}", "-config", "pki.cnf",
        "-extensions", "root_ext", "-keyout", "root.key", "-out", "root.pem")
    gen("req", "-new", "-newkey", "rsa:2048", "-nodes", "-sha256",
        "-subj", "/CN=127.0.0.1", "-config", "pki.cnf", "-keyout", "leaf.key", "-out", "leaf.csr")
    gen("x509", "-req", "-in", "leaf.csr", "-CA", "root.pem", "-CAkey", "root.key",
        "-CAcreateserial", "-days", "1", "-sha256", "-extfile", "pki.cnf",
        "-extensions", "leaf_ext", "-out", "leaf.pem")
    gen("verify", "-CAfile", "root.pem", "-purpose", "sslserver", "-verify_ip", "127.0.0.1", "leaf.pem")
    gen("x509", "-in", "root.pem", "-outform", "DER", "-out", "root.cer")
    (work / "root.key").unlink()
    cert = work / "root.cer"
    # Windows identifies a store entry by the SHA-1 thumbprint, not a signature.
    return cert, hashlib.sha1(cert.read_bytes(), usedforsecurity=False).hexdigest().upper()


class Fixture(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, work):
        super().__init__(("127.0.0.1", 0), Handler)
        self.records = []
        self.record_lock = threading.Lock()
        self.tls = None
        if work is not None:
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.minimum_version = ssl.TLSVersion.TLSv1_2
            tls.load_cert_chain(work / "leaf.pem", work / "leaf.key")
            # Wrap accepted connections in their worker and bound handshake time.
            self.tls = tls

    def finish_request(self, request, client_address):
        try:
            request.settimeout(4)
            if self.tls is None:
                super().finish_request(request, client_address)
            else:
                with self.tls.wrap_socket(request, server_side=True) as secured:
                    self.RequestHandlerClass(secured, client_address, self)
        except (OSError, ssl.SSLError):
            pass

    def requests(self):
        with self.record_lock:
            return list(self.records)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def send_test_response(self, status, headers=(), body=b""):
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_GET(self):
        with self.server.record_lock:
            self.server.records.append((
                self.path,
                tuple(self.headers.get_all("Range") or ()),
                any(name in self.headers for name in ("Authorization", "Proxy-Authorization", "Cookie", "Referer")),
            ))
        if self.path == PARTIAL:
            self.send_test_response(206, (("Content-Range", "bytes 0-0/14"),), b"t")
        elif self.path == REDIRECT:
            self.send_test_response(302, (("Location", "/redirect-target"),))
        elif self.path == "/redirect-target":
            self.send_test_response(200)
        else:
            self.send_test_response(404)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--disposable-runner", action="store_true", required=True)
    parser.add_argument("--check-untrusted-only", action="store_true", help="Do not change any Windows trust store.")
    args = parser.parse_args()
    if os.name != "nt" or os.getenv("GITHUB_ACTIONS") != "true" or os.getenv("RUNNER_ENVIRONMENT") != "github-hosted":
        raise SystemExit("Run only on a disposable GitHub-hosted Windows runner.")
    openssl = shutil.which("openssl.exe")
    if not openssl:
        program_files = Path(os.environ.get("ProgramFiles", r"C:\Program Files"))
        openssl = next((str(candidate) for candidate in [
            program_files / "OpenSSL-Win64/bin/openssl.exe",
            program_files / "Git/usr/bin/openssl.exe",
        ] if candidate.is_file()), None)
    certutil = Path(os.environ["SystemRoot"]) / "System32" / "certutil.exe"
    if not openssl or (not args.check_untrusted_only and not certutil.is_file()):
        raise SystemExit("Windows host does not provide the required synthetic TLS fixture tools.")
    repo = Path(__file__).resolve().parents[1]
    cargo = [
        "cargo", "test", "--release", "--features", "custom-protocol", "--locked",
        "--manifest-path", "src-tauri/Cargo.toml", "--bin", "MinioDropLink",
        "link_health::tests::windows_winhttp_loopback", "--", "--ignored", "--exact",
    ]
    # Build before trusting anything, and prevent Cargo from resolving new dependencies.
    offline_env = {**os.environ, "CARGO_NET_OFFLINE": "true"}
    subprocess.run(cargo[:cargo.index("link_health::tests::windows_winhttp_loopback")]
                   + ["--no-run"], cwd=repo, env=offline_env, check=True, timeout=240)
    expected = [(PARTIAL, ("bytes=0-0",), False), (REDIRECT, ("bytes=0-0",), False)]

    def check(phase, origin):
        completed = subprocess.run(cargo, cwd=repo, check=True, timeout=45, env={
            **offline_env, "MDL_LINK_HEALTH_TEST_PHASE": phase, "MDL_LINK_HEALTH_TEST_ORIGIN": origin,
        }, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if b"1 passed; 0 failed" not in completed.stdout:
            raise RuntimeError(f"Expected the exact Rust test to run ({phase}).")

    with Fixture(None) as fixture:
        server = threading.Thread(target=fixture.serve_forever, daemon=True)
        server.start()
        try:
            check("plain-http", f"http://127.0.0.1:{fixture.server_port}")
            if fixture.requests() != expected:
                raise RuntimeError("Plain HTTP did not preserve the exact range, omit private headers or block redirects.")
        finally:
            fixture.shutdown()
            server.join(5)

    with tempfile.TemporaryDirectory(prefix="mdl-winhttp-") as tmp:
        work = Path(tmp)
        ca, fingerprint = certificates(work, openssl)
        with Fixture(work) as fixture:
            server = threading.Thread(target=fixture.serve_forever, daemon=True)
            server.start()
            origin = f"https://127.0.0.1:{fixture.server_port}"
            try:
                check("untrusted", origin)
                if fixture.requests():
                    raise RuntimeError("An untrusted fixture received an HTTP request.")
                if not args.check_untrusted_only:
                    # This opt-in path can require Windows confirmation. The hosted
                    # CI default verifies rejection without touching trust stores.
                    try:
                        run_quiet([str(certutil), "-f", "-user", "-addstore", "Root", str(ca)])
                        check("trusted", origin)
                        if fixture.requests() != expected:
                            raise RuntimeError("Unexpected raw request, range, private header, or redirect follow.")
                    finally:
                        run_quiet([str(certutil), "-f", "-user", "-delstore", "Root", fingerprint])
            finally:
                fixture.shutdown()
                server.join(5)
    print("PASS: explicitly configured plain HTTP kept the exact GET/range and did not follow the redirect.")
    if args.check_untrusted_only:
        print("PASS: Windows WinHTTP refused a locally untrusted HTTPS certificate; zero requests to the HTTPS fixture and no trust-store changes.")
    else:
        print("PASS: WinHTTP refused untrusted TLS, preserved the exact HTTPS byte range and did not follow the 302.")


if __name__ == "__main__":
    main()
