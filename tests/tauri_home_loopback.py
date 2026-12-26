"""Isolated S3 fixture for the actual packaged Home Activity UI. Not app code."""
import json
import os
import pathlib
import re
import sys
import threading
import time
from http.server import ThreadingHTTPServer
from urllib.parse import unquote, urlsplit
import tauri_real_mc_loopback as fixture

NAMES = ('QA-arrival-one.bin', 'QA-arrival-two.bin', 'QA-arrival-failed.bin')
fixture.EXPECTED_OBJECTS = tuple(re.compile(r'/test-bucket/fixture/[0-9a-f]{32}/' + re.escape(n)) for n in NAMES[:2])

class HomeS3(fixture.ByteCheckingS3):
    rejected = 0
    release_file = None
    def _reply(self, status, body=b'', headers=None, length=None):
        if status == 200 and self.command == 'PUT' and unquote(urlsplit(self.path).path).endswith('/QA-arrival-one.bin'):
            deadline = time.monotonic() + 30
            while not type(self).release_file.is_file():
                if time.monotonic() >= deadline:
                    raise OSError('Synthetic first-completion gate timed out')
                time.sleep(.05)
        return super()._reply(status, body, headers, length)
    def do_PUT(self):
        path = unquote(urlsplit(self.path).path)
        if re.fullmatch(r'/test-bucket/fixture/[0-9a-f]{32}/QA-arrival-failed\.bin', path):
            # Drain only the known bounded synthetic body before a deterministic
            # service rejection, including AWS stream-framed requests.
            try:
                if 'chunked' in self.headers.get('Transfer-Encoding','').lower():
                    fixture.chunked(self.rfile)
                else:
                    fixture.exact(self.rfile, int(self.headers.get('Content-Length', '-1')))
            except (OSError, ValueError):
                self.close_connection = True
            with self.lock:
                type(self).rejected += 1
            self._error('AccessDenied', 403)
            return
        super().do_PUT()

def main():
    if os.name != 'nt' or os.environ.get('GITHUB_ACTIONS') != 'true' or len(sys.argv) != 2:
        raise SystemExit('Disposable Windows Actions only')
    root = pathlib.Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    run = pathlib.Path(sys.argv[1]).resolve(strict=True)
    if run.parent != root or not run.name.startswith('mdl-webview-qa-'):
        raise SystemExit('Unowned fixture directory')
    for name in NAMES:
        with (run / name).open('xb') as out:
            for _ in range(160):
                out.write(fixture.BODY_BLOCK)
    HomeS3.release_file = run / 'home-first-release'
    with ThreadingHTTPServer(('127.0.0.1', 0), HomeS3) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        (run / 'home-loopback.port').write_text(str(server.server_port), encoding='ascii')
        while True:
            with HomeS3.lock:
                state = dict(active=HomeS3.active, peak=HomeS3.peak,
                             successes=len(HomeS3.puts), rejected=HomeS3.rejected,
                             failures=len(HomeS3.failures))
            p = run / 'home-loopback.tmp'
            p.write_text(json.dumps(state), encoding='ascii')
            try:
                p.replace(run / 'home-loopback.json')
            except PermissionError:
                pass  # bounded CI reader can hold one previous frame briefly
            time.sleep(.1)

if __name__ == '__main__':
    main()
