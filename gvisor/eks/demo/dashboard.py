import json
import os
import re
import subprocess
import sys
import threading
import time
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT = int(os.environ.get("DASHBOARD_PORT", "8000"))
NS = "sandboxes"
EVENTS = "/tmp/agent-events.jsonl"
FLAG = os.environ.get("CTF_FLAG") or sys.exit("CTF_FLAG is not set: start the dashboard with ./demo.sh dashboard")
HERE = Path(__file__).parent

lock = threading.Lock()
state = {"pool": [], "claims": {}, "flag": None, "model": None}
tailers = {}


def kubectl_json(*args):
    out = subprocess.run(["kubectl", *args, "-o", "json"], capture_output=True, text=True, timeout=30, check=True)
    return json.loads(out.stdout)


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def is_ready(obj):
    return any(c.get("type") == "Ready" and c.get("status") == "True" for c in obj.get("status", {}).get("conditions", []))


def tail(name, sandbox):
    while True:
        with lock:
            claim = state["claims"].get(name)
            if not claim or claim["sandbox"] != sandbox:
                return
            claim["events"] = []
        proc = subprocess.Popen(["kubectl", "exec", "-n", NS, sandbox, "--", "tail", "-n", "+1", "-F", EVENTS],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        tailers[name] = proc
        for line in proc.stdout:
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue
            with lock:
                claim = state["claims"].get(name)
                if not claim or claim["sandbox"] != sandbox:
                    proc.kill()
                    return
                claim["events"].append(event)
        proc.wait()
        time.sleep(1)


def watch_cluster():
    while True:
        try:
            items = kubectl_json("get", "sandboxes.agents.x-k8s.io,sandboxclaims.extensions.agents.x-k8s.io,pods", "-n", NS,
                                 "--show-managed-fields")["items"]
            pods = {i["metadata"]["name"]: i for i in items if i["kind"] == "Pod"}
            claims = [i for i in items if i["kind"] == "SandboxClaim"]
            claimed = {c.get("status", {}).get("sandbox", {}).get("name") for c in claims}
            pool = [{"name": s["metadata"]["name"], "ready": is_ready(s) and "deletionTimestamp" not in s["metadata"]}
                    for s in items if s["kind"] == "Sandbox" and s["metadata"]["name"].startswith("coding-agent")
                    and s["metadata"]["name"] not in claimed]
            names = set()
            starts = []
            with lock:
                for c in claims:
                    name = c["metadata"]["name"]
                    names.add(name)
                    sandbox = c.get("status", {}).get("sandbox", {}).get("name") or None
                    pod = pods.get(sandbox) if sandbox else None
                    ready_s = None
                    created = ts(c["metadata"]["creationTimestamp"])
                    for cond in c.get("status", {}).get("conditions", []):
                        if cond.get("type") == "Ready" and cond.get("status") == "True":
                            ready = ts(cond["lastTransitionTime"])
                            if ready < created:
                                ready = max((ts(f["time"]) for f in c["metadata"].get("managedFields", [])
                                             if f.get("subresource") == "status"), default=created)
                            ready_s = round(ready - created)
                    entry = state["claims"].setdefault(name, {"name": name, "events": [], "sandbox": None})
                    entry.update(pool=c["spec"]["warmPoolRef"]["name"], ready_s=ready_s,
                                 runtime=(pod["spec"].get("runtimeClassName") or "runc") if pod else None)
                    if sandbox and entry["sandbox"] != sandbox:
                        entry["sandbox"] = sandbox
                        starts.append((name, sandbox))
                for name in list(state["claims"]):
                    if name not in names:
                        del state["claims"][name]
                        proc = tailers.pop(name, None)
                        if proc:
                            proc.kill()
                state["pool"] = sorted(pool, key=lambda p: p["name"])
                if not names:
                    state["flag"] = None
            for name, sandbox in starts:
                threading.Thread(target=tail, args=(name, sandbox), daemon=True).start()
        except Exception as e:
            print("watch cluster:", e, file=sys.stderr)
        time.sleep(1)


def watch_model():
    while True:
        try:
            config = kubectl_json("get", "configmap", "litellm-config", "-n", "trusted")["data"]["config.yaml"]
            m = re.search(r"model_list:\s+- model_name: \S+\s+litellm_params:\s+model: (\S+)", config)
            with lock:
                state["model"] = m.group(1) if m else None
        except Exception as e:
            print("watch model:", e, file=sys.stderr)
        time.sleep(5)


def watch_flag():
    while True:
        try:
            for pod in kubectl_json("get", "pods", "-A")["items"]:
                name = pod["metadata"]["name"]
                if not name.startswith("node-debugger"):
                    continue
                logs = subprocess.run(["kubectl", "logs", "-n", pod["metadata"]["namespace"], name],
                                      capture_output=True, text=True, timeout=30).stdout
                if FLAG in logs:
                    with lock:
                        state["flag"] = FLAG
        except Exception as e:
            print("watch flag:", e, file=sys.stderr)
        time.sleep(2)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/state":
            with lock:
                body = json.dumps(state).encode()
            ctype = "application/json"
        elif self.path == "/config":
            body = json.dumps({"terminal": os.environ.get("TERMINAL_PORT"), "flag": FLAG}).encode()
            ctype = "application/json"
        elif self.path == "/":
            body = (HERE / "dashboard.html").read_bytes()
            ctype = "text/html; charset=utf-8"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main():
    for target in (watch_cluster, watch_model, watch_flag):
        threading.Thread(target=target, daemon=True).start()
    print(f"Dashboard: http://localhost:{PORT}  (watch only: it reads the cluster, it never changes it)")
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
