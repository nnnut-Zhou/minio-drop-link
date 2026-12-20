"""Legacy WinForms integration runner. The S3 fixture is shared with Tauri."""
import argparse
import hashlib
from http.server import ThreadingHTTPServer
import pathlib
import subprocess
import threading

from s3_loopback_fixture import S3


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
