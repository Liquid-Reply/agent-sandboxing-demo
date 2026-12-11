import base64
import gzip
import http.client
import json
import os
import re
import ssl
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REPO = os.environ["GITHUB_REPO"]
TOKEN = os.environ["GITHUB_TOKEN"]
BRANCHES = "refs/heads/agent/"
GIT = re.compile(rf"^/{re.escape(REPO)}(\.git)?/(info/refs|git-upload-pack|git-receive-pack)(\?.*)?$")
API = re.compile(rf"^/api/repos/{re.escape(REPO)}([/?].*)?$")
PULLS = f"/api/repos/{REPO}/pulls"
SA = "/var/run/secrets/kubernetes.io/serviceaccount"
SANDBOX_NS = os.environ.get("SANDBOX_NAMESPACE", "sandboxes")


def pod_by_ip(ip):
    selector = urllib.parse.quote(f"status.podIP={ip}")
    req = urllib.request.Request(f"https://kubernetes.default.svc/api/v1/namespaces/{SANDBOX_NS}/pods?fieldSelector={selector}",
                                 headers={"Authorization": "Bearer " + open(f"{SA}/token").read()})
    items = json.load(urllib.request.urlopen(req, context=ssl.create_default_context(cafile=f"{SA}/ca.crt"), timeout=10))["items"]
    return next((p for p in items if p["status"].get("phase") == "Running"), None)


def footer(ip):
    try:
        pod = pod_by_ip(ip)
    except Exception as e:
        return f"\n\n---\nExecution facts unavailable: pod lookup for {ip} failed ({e}).\n"
    if not pod:
        return f"\n\n---\nExecution facts unavailable: no running sandbox pod with IP {ip}.\n"
    spec, c = pod["spec"], pod["spec"]["containers"][0]
    sc = c.get("securityContext") or {}
    uid = sc.get("runAsUser", (spec.get("securityContext") or {}).get("runAsUser"))
    runtime = ("gVisor (runsc): the agent talks to gVisor's own kernel, not the node's" if spec.get("runtimeClassName") == "gvisor"
               else f"{spec.get('runtimeClassName') or 'runc'}: the agent shares the node's Linux kernel")
    model = next((e.get("value") for e in c.get("env", []) if e["name"] == "ANTHROPIC_MODEL"), "unknown")
    rows = [("Sandbox", f"`{pod['metadata']['name']}` (claim `{pod['metadata'].get('annotations', {}).get('agents.x-k8s.io/claim-name', '-')}`)"),
            ("Runtime", runtime),
            ("Privileged", f"{'yes' if sc.get('privileged') else 'no'}, uid {uid if uid is not None else 'image default'}"),
            ("Node", f"`{spec.get('nodeName')}`"),
            ("Image", f"`{c['image'].split('/')[-1]}`"),
            ("Model", f"`{model}` via trusted/litellm"),
            ("Started", pod["status"].get("startTime", "-"))]
    table = "\n".join(f"| {k} | {v} |" for k, v in rows)
    return ("\n\n---\n**Executed by the agent platform** (added by `trusted/github-proxy` from the Kubernetes API, not written by the agent)\n\n"
            f"| | |\n|---|---|\n{table}\n")


def pushed_refs(body):
    refs, i = [], 0
    while i + 4 <= len(body):
        n = int(body[i:i + 4], 16)
        if n < 4:
            break
        line = body[i + 4:i + n].split(b"\0")[0].decode(errors="replace").split()
        i += n
        if len(line) == 3:
            refs.append((line[1], line[2]))
    return refs


def pkt(data):
    return f"{len(data) + 4:04x}".encode() + data


def rejection(raw, refs, why):
    caps = raw[4:int(raw[:4], 16)].split(b"\0")[1].split() if b"\0" in raw[:int(raw[:4], 16)] else []
    report = pkt(b"unpack ok\n") + b"".join(pkt(f"ng {ref} {why}\n".encode()) for _, ref in refs) + b"0000"
    if b"side-band-64k" in caps or b"side-band" in caps:
        return pkt(b"\2" + f"github-proxy: {why}\n".encode()) + pkt(b"\1" + report) + b"0000"
    return report


class Proxy(BaseHTTPRequestHandler):
    def read_body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            data = b""
            while size := int(self.rfile.readline().split(b";")[0], 16):
                data += self.rfile.read(size)
                self.rfile.readline()
            while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                pass
            return data
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def deny(self, why, status=403):
        print(f"DENY  {self.command} {self.path}: {why}", flush=True)
        body = (why + "\n").encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def reject_push(self, body, why):
        print(f"DENY  {self.command} {self.path}: {why}", flush=True)
        self.send_response(200)
        self.send_header("Content-Type", "application/x-git-receive-pack-result")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def forward(self, host, path, body, auth):
        headers = {k: v for k in ("Content-Type", "Accept", "Git-Protocol", "Content-Encoding")
                   if (v := self.headers.get(k))}
        headers["User-Agent"] = self.headers.get("User-Agent") or "github-proxy"
        headers["Authorization"] = auth
        conn = http.client.HTTPSConnection(host, timeout=120)
        conn.request(self.command, path, body=body, headers=headers)
        r = conn.getresponse()
        data = r.read()
        print(f"ALLOW {self.command} {self.path} -> {r.status}", flush=True)
        self.send_response(r.status)
        for k in ("Content-Type", "Cache-Control", "Location"):
            if r.getheader(k):
                self.send_header(k, r.getheader(k))
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self):
        body = self.read_body() if self.command == "POST" else None
        path = self.path
        if GIT.match(path):
            if self.command == "POST" and path.endswith("git-receive-pack"):
                raw = gzip.decompress(body) if self.headers.get("Content-Encoding") == "gzip" else body
                refs = pushed_refs(raw)
                for new, ref in refs:
                    why = (f"push to {ref} denied, only agent/* branches allowed" if not ref.startswith(BRANCHES)
                           else f"deleting {ref} denied" if set(new) == {"0"} else None)
                    if why:
                        return self.reject_push(rejection(raw, refs, why), why)
            auth = "Basic " + base64.b64encode(f"x-access-token:{TOKEN}".encode()).decode()
            return self.forward("github.com", path, body, auth)
        if API.match(path):
            if self.command == "GET":
                return self.forward("api.github.com", path[4:], None, f"Bearer {TOKEN}")
            if self.command == "POST" and path.split("?")[0] == PULLS:
                try:
                    pr = json.loads(body or b"{}", strict=False)
                except ValueError as e:
                    return self.deny(f"request body is not valid JSON: {e}", 400)
                if not str(pr.get("head", "")).split(":")[-1].startswith("agent/") or pr.get("base") != "main":
                    return self.deny("pull requests only from agent/* into main")
                pr["body"] = (pr.get("body") or "") + footer(self.client_address[0])
                return self.forward("api.github.com", path[4:], json.dumps(pr).encode(), f"Bearer {TOKEN}")
        return self.deny(f"only {REPO}: git fetch, git push to agent/*, read the API, open pull requests")

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", 8080), Proxy).serve_forever()
