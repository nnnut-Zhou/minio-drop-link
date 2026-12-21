"""Exercise the installed UI's same production entry in the exact portable package on CI."""
import os
from pathlib import Path
import subprocess
import sys
import threading
from tauri_template_connection_windows import Fixture

if os.name != "nt" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
    raise RuntimeError("disposable Windows runner required")
with Fixture() as upload, Fixture(download=True) as download:
    for f in (upload, download):
        threading.Thread(target=f.serve_forever, daemon=True).start()
    env = os.environ.copy()
    env.update(MDL_CONN_UPLOAD=upload.origin, MDL_CONN_DOWNLOAD=download.origin)
    args = ["powershell.exe","-NoProfile","-NonInteractive","-STA","-File",
            str(Path("scripts/capture-tauri-ui.ps1").resolve()),
            "-PortableZip",sys.argv[1],"-OutputDirectory",sys.argv[2],"-Desktop","-ConnectionOnly"]
    try:
        subprocess.run(args, env=env, timeout=350, check=True)
    finally:
        for f in (upload, download):
            f.release_stall.set()
            f.shutdown()
    if download.rows or not upload.rows or any(not row[2] for row in upload.rows):
        raise RuntimeError("unexpected destination or mutation")
    if {row[1] for row in upload.rows} != {"exists-fixture","denied-fixture"}:
        raise RuntimeError("both edited bucket drafts must reach read-only S3")
    print("PASS: actual modal made read-only S3 requests to both edited buckets, with no download-endpoint requests.")
