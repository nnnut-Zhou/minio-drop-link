"""Disposable Windows native MinioDropLink banner fixture; only synthetic local S3."""
import argparse
import hashlib
import importlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, unquote, urlsplit

BLOCK = bytes((i * 29 + 7) % 251 for i in range(65536))
NAMES = ("synthetic first.bin", "synthetic second.bin")
BODY = BLOCK * 160
BODY_SHA = hashlib.sha256(BODY).hexdigest()
BUCKET = "notify-fixture"
PREFIX = "toast-test"
KEY = re.compile(rf"/{BUCKET}/{PREFIX}/[0-9a-f]{{32}}/({'|'.join(map(re.escape,NAMES))})")


def server_types(base):
    class State:
        def __init__(self, root):
            self.root = root
            self.lock = threading.Lock()
            self.active = 0
            self.peak = 0
            self.failures = []
            self.uploads = []
            self.objects = {}
            self.sign_heads = set()
            self.released = threading.Event()

        def mark(self, name):
            (self.root / name).touch(exist_ok=True)

    class Handler(base.S3):
        def setup(self):
            self.request.settimeout(22)
            super().setup()

        def do_GET(self):
            url = urlsplit(self.path)
            query = parse_qs(url.query, keep_blank_values=True)
            if url.path.rstrip("/") == f"/{BUCKET}" and set(query) == {"location"}:
                return self._reply(200, b'<LocationConstraint xmlns="http://s3.amazonaws.com/doc/2006-03-01/">us-east-1</LocationConstraint>',
                                   {"Content-Type": "application/xml"})
            if url.path.rstrip("/") == f"/{BUCKET}" and set(query) == {"object-lock"}:
                return self._error("ObjectLockConfigurationNotFoundError")
            if self.server.role == "upload" and url.path.rstrip("/") == f"/{BUCKET}" and (
                not query or "list-type" in query or "prefix" in query
            ):
                return self._reply(200, b'<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><IsTruncated>false</IsTruncated></ListBucketResult>',
                                   {"Content-Type": "application/xml"})
            self._error("NoSuchKey")

        def do_HEAD(self):
            parsed = urlsplit(self.path)
            path = unquote(parsed.path)
            if path.rstrip("/") == f"/{BUCKET}":
                return self._reply(200, headers={"x-amz-bucket-region": "us-east-1"})
            state = self.server.state
            with state.lock:
                obj = state.objects.get(path)
                if obj is not None and self.server.role == "sign":
                    state.sign_heads.add(path)
            if obj is None:
                return self._error("NoSuchKey")
            from email.utils import formatdate
            return self._reply(200, headers={"Last-Modified": formatdate(usegmt=True),
                "ETag": '"77ea0c2a31f3f019b1b127a1cc2a200a"', "Content-Type": "application/octet-stream"}, length=obj)

        def do_PUT(self):
            state = self.server.state
            if self.server.role != "upload":
                with state.lock:
                    state.failures.append("sign endpoint received a write")
                return self._error("MethodNotAllowed", 405)
            path = unquote(urlsplit(self.path).path)
            item = KEY.fullmatch(path)
            if not item:
                with state.lock:
                    state.failures.append("unexpected synthetic object")
                return self._error("InvalidRequest", 400)
            with state.lock:
                state.active += 1
                state.peak = max(state.peak,state.active)
            try:
                if item.group(1) == NAMES[0]:
                    state.mark("first-upload-received")
                if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
                    payload = base.chunked(self.rfile)
                else:
                    payload = base.exact(self.rfile, int(self.headers.get("Content-Length", "-1")))
                framed = "aws-chunked" in self.headers.get("Content-Encoding", "").lower()
                framed = framed or len(payload)!=len(BODY) and self.headers.get("x-amz-content-sha256", "").startswith("STREAMING-")
                if framed:
                    stream = io.BytesIO(payload)
                    payload = base.chunked(stream)
                    if stream.read(1):
                        raise ValueError("trailing aws chunk data")
                if len(payload)!=len(BODY) or hashlib.sha256(payload).hexdigest()!=BODY_SHA:
                    raise ValueError("synthetic bytes differ")
                if item.group(1)==NAMES[0]:
                    until = time.monotonic()+20
                    while not (state.root/"release-first-upload").is_file() and not state.released.wait(.05):
                        if time.monotonic() >= until:
                            raise ValueError("first upload release deadline")
                with state.lock:
                    state.uploads.append(path)
                    state.objects[path] = len(payload)
                self._reply(200, headers={"ETag": '"77ea0c2a31f3f019b1b127a1cc2a200a"'})
            except (OSError, ValueError):
                with state.lock:
                    state.failures.append("object write did not complete")
                self.close_connection = True
                self._error("InvalidRequest", 400)
            finally:
                with state.lock:
                    state.active -= 1

        def refuse(self):
            with self.server.state.lock:
                self.server.state.failures.append("unexpected modifying request")
            self._error("MethodNotAllowed", 405)
        do_POST = do_DELETE = do_PATCH = refuse

    class Server(base.ThreadingHTTPServer):
        daemon_threads = True
        def __init__(self, role, state):
            super().__init__(("127.0.0.1",0), Handler)
            self.role = role
            self.state = state
    return State, Server


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--installer", type=Path, required=True)
    cli.add_argument("--output", type=Path, required=True)
    cli.add_argument("--repo-root", type=Path, default=Path.cwd())
    cli.add_argument("--require-banner", action="store_true")
    args = cli.parse_args()
    if (os.name,os.getenv("GITHUB_ACTIONS"),os.getenv("RUNNER_ENVIRONMENT")) != ("nt","true","github-hosted"):
        cli.error("this fixture requires an interactive disposable GitHub-hosted Windows desktop")
    runner = Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
    output = args.output.resolve()
    if not output.is_relative_to(runner) or output==runner or output.exists():
        cli.error("use a fresh output directory strictly below RUNNER_TEMP")
    sys.dont_write_bytecode = True
    sys.path.insert(0,str(args.repo_root.resolve()/"tests"))
    base = importlib.import_module("tauri_real_mc_loopback")
    State, Server = server_types(base)
    output.mkdir()
    with tempfile.TemporaryDirectory(prefix="mdl-native-toast-",dir=runner) as raw:
        work=Path(raw)
        for name in NAMES:
            (work/name).write_bytes(BODY)
        state=State(work)
        with Server("upload",state) as upload, Server("sign",state) as sign:
            threads=[threading.Thread(target=s.serve_forever,daemon=True) for s in (upload,sign)]
            for thread in threads: thread.start()
            argv=["powershell.exe","-NoLogo","-NoProfile","-NonInteractive","-ExecutionPolicy","Bypass","-STA",
                  "-File",str(Path(__file__).with_name("test-tauri-notification-native.ps1")),
                  "-Installer",str(args.installer.resolve(strict=True)),"-Work",str(work),"-Output",str(output),
                  "-UploadPort",str(upload.server_port),"-SignPort",str(sign.server_port)]
            if args.require_banner: argv.append("-RequireBanner")
            proc=subprocess.Popen(argv,creationflags=subprocess.CREATE_NEW_PROCESS_GROUP)
            try:
                status=proc.wait(timeout=165)
            except BaseException:
                if proc.poll() is None:
                    subprocess.run(["taskkill.exe","/PID",str(proc.pid),"/T","/F"],timeout=12,check=False,
                                   stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
                raise
            finally:
                state.released.set()
                for server in (upload,sign): server.shutdown()
                for thread in threads: thread.join()
        stage_file=output/"fixture-stage.json"
        try:
            stage=json.loads(stage_file.read_text(encoding="utf-8-sig"))
        except (OSError, ValueError):
            stage={"Stage":"bootstrap-before-stage-proof","Outcome":"unknown"}
        with state.lock:
            ordered=[KEY.fullmatch(item).group(1) for item in state.uploads]
            queue_verified=(not state.failures and ordered==list(NAMES) and state.peak==1
                            and state.sign_heads==set(state.uploads))
            proof={"uploadCount":len(state.uploads),"uploadPeak":state.peak,"signMetadataReads":len(state.sign_heads),
                   "bytesVerified":sum(state.objects.values()),"fixtureErrors":state.failures,
                   "nativeExitCode":status,"nativeStage":stage.get("Stage"),"queueVerified":queue_verified}
            (output/"synthetic-s3-proof.json").write_text(json.dumps(proof,indent=2),encoding="utf8")
        if status:
            # Preserve the earliest native diagnostic. Missing transfers are
            # an expected consequence of bootstrap/registration failure.
            print(f"Native fixture stopped at {stage.get('Stage','unknown')} (exit={status}, "
                  f"validated queue={queue_verified}); see fixture-stage.json.",file=sys.stderr)
            raise SystemExit(status)
        if not queue_verified:
            raise RuntimeError("native fixture ran but independent S3 queue proof failed; see synthetic-s3-proof.json")
    print("PASS: installed app uploaded and signed two synthetic 10 MiB files using two loopback listeners.")

if __name__=="__main__":
    main()
