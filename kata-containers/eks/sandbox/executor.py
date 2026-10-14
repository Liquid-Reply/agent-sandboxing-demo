"""Minimal code-execution endpoint that runs inside the Kata sandbox.

Stdlib only, so it runs on the stock python:*-slim image (mounted from a
ConfigMap, no image build). It is deliberately dumb: it executes whatever it
receives. Isolation comes from Kata (VM boundary) and the NetworkPolicy (no
egress), not from this code.

Python state (variables, imports) persists between /execute calls, like a
Jupyter kernel. It lives in a worker subprocess, so code that crashes or exits
the interpreter only resets that state; the HTTP server keeps running.

  GET  /             -> health
  POST /execute      -> {"code": "..."}                 => {"stdout", "stderr", "exit_code"}
  POST /shell        -> {"command": "..."}              => {"stdout", "stderr", "exit_code"}
  POST /files/write  -> {"path": "...", "content_b64"}  => {"path", "size"}
  POST /files/read   -> {"path": "..."}                 => {"path", "size", "content_b64"}
  POST /reset        -> {}                              => {"status"}   (clears Python state)

Relative paths resolve against /tmp, the only writable directory.
"""

import base64
import json
import os
import select
import subprocess
import sys
import tempfile
import threading
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("EXECUTOR_PORT", "8888"))
TIMEOUT = float(os.environ.get("EXECUTOR_TIMEOUT_SECONDS", "30"))
WORKDIR = os.environ.get("EXECUTOR_WORKDIR", "/tmp")
MAX_BODY = 8 * 1024 * 1024   # file uploads are base64 in the JSON body
MAX_FILE = 4 * 1024 * 1024
MAX_OUTPUT = 16 * 1024


def _tail(f) -> str:
    size = f.seek(0, os.SEEK_END)
    f.seek(max(0, size - MAX_OUTPUT))
    return f.read().decode(errors="replace")


def worker_main(rfd: int, wfd: int) -> None:
    """Persistent interpreter: one JSON request per line in, one result per line out.

    Output is captured at the fd level, so prints from child processes land in
    the result too, and never corrupt the protocol pipes.
    """
    namespace = {"__name__": "__main__"}
    rx, tx = os.fdopen(rfd, "r"), os.fdopen(wfd, "w")
    for line in rx:
        code = json.loads(line)["code"]
        exit_code = 0
        with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
            saved = os.dup(1), os.dup(2)
            os.dup2(out.fileno(), 1)
            os.dup2(err.fileno(), 2)
            try:
                exec(compile(code, "<sandbox>", "exec"), namespace)
            except SystemExit as e:
                if e.code is None or isinstance(e.code, int):
                    exit_code = e.code or 0
                else:
                    print(e.code, file=sys.stderr)
                    exit_code = 1
            except BaseException as e:   # drop this frame, show only the user's code
                traceback.print_exception(e.with_traceback(e.__traceback__.tb_next))
                exit_code = 1
            finally:
                sys.stdout.flush()
                sys.stderr.flush()
                os.dup2(saved[0], 1)
                os.dup2(saved[1], 2)
                os.close(saved[0])
                os.close(saved[1])
            result = {"stdout": _tail(out), "stderr": _tail(err), "exit_code": exit_code}
        tx.write(json.dumps(result) + "\n")
        tx.flush()


class Kernel:
    """Owns the worker process; restarts it lazily after a crash, timeout or reset."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.proc = None

    def _start(self) -> None:
        to_worker_r, self.tx_fd = os.pipe()
        self.rx_fd, from_worker_w = os.pipe()
        self.proc = subprocess.Popen(
            [sys.executable, __file__, "--worker", str(to_worker_r), str(from_worker_w)],
            pass_fds=(to_worker_r, from_worker_w),
            stdin=subprocess.DEVNULL,
            cwd=WORKDIR,
        )
        os.close(to_worker_r)
        os.close(from_worker_w)
        self.rx = os.fdopen(self.rx_fd, "r")

    def _stop(self) -> None:
        if self.proc:
            self.proc.kill()
            self.proc.wait()
            os.close(self.tx_fd)
            self.rx.close()
            self.proc = None

    def reset(self) -> None:
        with self.lock:
            self._stop()

    def execute(self, code: str) -> dict:
        with self.lock:
            if self.proc and self.proc.poll() is not None:
                self._stop()   # died between calls (e.g. OOM-killed)
            if not self.proc:
                self._start()
            os.write(self.tx_fd, (json.dumps({"code": code}) + "\n").encode())
            ready, _, _ = select.select([self.rx], [], [], TIMEOUT)
            line = self.rx.readline() if ready else None
            if line:
                return json.loads(line)
            rc = self.proc.poll()
            self._stop()
            if line is None:
                return {"stdout": "", "stderr": f"timeout after {TIMEOUT}s; Python state was reset", "exit_code": 124}
            return {"stdout": "", "stderr": f"interpreter exited ({rc}); Python state was reset", "exit_code": rc or 1}


KERNEL = Kernel()


def run_shell(command: str) -> dict:
    try:
        proc = subprocess.run(
            ["sh", "-c", command], capture_output=True, text=True, timeout=TIMEOUT, cwd=WORKDIR
        )
        return {
            "stdout": proc.stdout[-MAX_OUTPUT:],
            "stderr": proc.stderr[-MAX_OUTPUT:],
            "exit_code": proc.returncode,
        }
    except subprocess.TimeoutExpired:
        return {"stdout": "", "stderr": f"timeout after {TIMEOUT}s", "exit_code": 124}


def write_file(path: str, content_b64: str) -> dict:
    data = base64.b64decode(content_b64)
    if len(data) > MAX_FILE:
        raise ValueError(f"file larger than {MAX_FILE} bytes")
    path = os.path.join(WORKDIR, path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    return {"path": path, "size": len(data)}


def read_file(path: str) -> dict:
    path = os.path.join(WORKDIR, path)
    if os.path.getsize(path) > MAX_FILE:
        raise ValueError(f"file larger than {MAX_FILE} bytes")
    with open(path, "rb") as f:
        data = f.read()
    return {"path": path, "size": len(data), "content_b64": base64.b64encode(data).decode()}


# path -> (handler, required string fields)
ROUTES = {
    "/execute": (lambda b: KERNEL.execute(b["code"]), ("code",)),
    "/shell": (lambda b: run_shell(b["command"]), ("command",)),
    "/files/write": (lambda b: write_file(b["path"], b["content_b64"]), ("path", "content_b64")),
    "/files/read": (lambda b: read_file(b["path"]), ("path",)),
    "/reset": (lambda b: KERNEL.reset() or {"status": "reset"}, ()),
}


class Handler(BaseHTTPRequestHandler):
    def _reply(self, status: int, payload: dict) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path == "/":
            self._reply(200, {"status": "ok"})
        else:
            self._reply(404, {"error": "not found"})

    def do_POST(self) -> None:
        if self.path not in ROUTES:
            self._reply(404, {"error": "not found"})
            return
        handler, fields = ROUTES[self.path]
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            self._reply(400, {"error": f"body must be at most {MAX_BODY} bytes"})
            return
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
            if not all(isinstance(body.get(f), str) for f in fields):
                raise TypeError
        except (ValueError, TypeError, AttributeError):
            self._reply(400, {"error": f"expected JSON with string fields {list(fields)}"})
            return
        try:
            self._reply(200, handler(body))
        except (OSError, ValueError) as e:
            self._reply(400, {"error": f"{type(e).__name__}: {e}"})

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write("executor: " + fmt % args + "\n")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--worker"]:
        worker_main(int(sys.argv[2]), int(sys.argv[3]))
    else:
        print(f"executor listening on :{PORT}", flush=True)
        ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
