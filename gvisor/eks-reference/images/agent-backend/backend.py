import base64
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime

import boto3
import jwt

REPO = os.environ["GITHUB_REPO"]
SECRET_ID = os.environ["GITHUB_APP_SECRET"]
NS = os.environ.get("SANDBOX_NAMESPACE", "sandboxes")
POOL = os.environ.get("WARM_POOL", "coding-agent")
POLL_SECONDS = int(os.environ.get("POLL_SECONDS", "10"))
AGENT_TIMEOUT = int(os.environ.get("AGENT_TIMEOUT", "900"))
LABEL = "agent"
WORKING_LABEL = "in-sandbox"
API = "https://api.github.com"

PROMPT = """You are a coding agent working on GitHub issue #{number} of this repository.

Title: {title}

{body}

Implement the change, install the dependencies, run the tests and make them pass. Commit your work with a message that references #{number}. Do not push."""

PR_BODY = """Closes #{number}

Built by a coding agent in the gVisor sandbox `{sandbox}`. The sandbox had no GitHub credentials and no internet access: the agent backend copied the code in, took the commits out as a git bundle and pushed them."""


def log(key, text):
    print(f"[{key}] {text}", flush=True)


class GitHub:
    def __init__(self):
        secret = boto3.client("secretsmanager").get_secret_value(SecretId=SECRET_ID)["SecretString"]
        app = json.loads(secret)
        self.app_id = str(app["app_id"])
        self.private_key = app["private_key"]
        self.token = None
        self.expires = 0.0
        self.lock = threading.Lock()

    def request(self, method, path, body=None, token=None):
        req = urllib.request.Request(API + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None)
        req.add_header("Authorization", f"Bearer {token or self.installation_token()}")
        req.add_header("Accept", "application/vnd.github+json")
        req.add_header("X-GitHub-Api-Version", "2022-11-28")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"GitHub {method} {path}: {e.code} {e.read().decode()[:300]}") from None
        return json.loads(data) if data else None

    def installation_token(self):
        with self.lock:
            if time.time() > self.expires - 300:
                now = int(time.time())
                app_jwt = jwt.encode({"iat": now - 60, "exp": now + 540, "iss": self.app_id},
                                     self.private_key, algorithm="RS256")
                installation = self.request("GET", f"/repos/{REPO}/installation", token=app_jwt)
                token = self.request("POST", f"/app/installations/{installation['id']}/access_tokens",
                                     {"repositories": [REPO.split("/")[1]]}, token=app_jwt)
                self.token = token["token"]
                self.expires = datetime.fromisoformat(token["expires_at"].replace("Z", "+00:00")).timestamp()
            return self.token

    def git_auth(self):
        basic = base64.b64encode(f"x-access-token:{self.installation_token()}".encode()).decode()
        return ["-c", f"http.extraHeader=Authorization: Basic {basic}"]


def run(*cmd, input=None, timeout=300, text=True):
    result = subprocess.run(cmd, input=input, capture_output=True, text=text, timeout=timeout)
    if result.returncode != 0:
        err = result.stderr if text else result.stderr.decode(errors="replace")
        raise RuntimeError(f"{' '.join(cmd[:4])}: {err.strip()[-300:]}")
    return result.stdout


def kubectl(*args, **kw):
    return run("kubectl", *args, **kw)


def exec_in(pod, script, **kw):
    return kubectl("exec", "-i", "-n", NS, pod, "--", "bash", "-lc", script, **kw)


def claim_sandbox(name):
    claim = {"apiVersion": "extensions.agents.x-k8s.io/v1beta1", "kind": "SandboxClaim",
             "metadata": {"name": name, "namespace": NS},
             "spec": {"warmPoolRef": {"name": POOL}}}
    kubectl("delete", "-n", NS, "sandboxclaim", name, "--ignore-not-found", "--wait=true", timeout=120)
    kubectl("create", "-f", "-", input=json.dumps(claim))
    kubectl("wait", "-n", NS, "--for=condition=Ready", f"sandboxclaim/{name}", "--timeout=300s", timeout=320)
    return kubectl("get", "-n", NS, "sandboxclaim", name, "-o", "jsonpath={.status.sandbox.name}").strip()


def run_agent(key, pod, prompt):
    proc = subprocess.Popen(
        ["kubectl", "exec", "-i", "-n", NS, pod, "--", "bash", "-lc",
         "cd work && exec claude -p --output-format stream-json --verbose --dangerously-skip-permissions"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    timer = threading.Timer(AGENT_TIMEOUT, proc.kill)
    timer.start()
    proc.stdin.write(prompt)
    proc.stdin.close()
    for line in proc.stdout:
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if event.get("type") == "assistant":
            for block in event.get("message", {}).get("content", []):
                if block.get("type") == "tool_use":
                    log(key, f"{block.get('name')} {json.dumps(block.get('input', {}))[:150]}")
        elif event.get("type") == "result":
            log(key, f"agent finished: {event.get('num_turns')} turns, {event.get('duration_ms', 0) // 1000} s")
    proc.wait()
    timer.cancel()
    if proc.returncode != 0:
        raise RuntimeError(f"agent exited with {proc.returncode}")


def handle_issue(gh, issue):
    number = issue["number"]
    key = f"issue-{number}"
    branch = f"agent/{key}"
    try:
        sandbox = claim_sandbox(key)
        log(key, f"sandbox {sandbox} claimed")
        with tempfile.TemporaryDirectory() as tmp:
            repo = os.path.join(tmp, "repo")
            run("git", *gh.git_auth(), "clone", "-q", f"https://github.com/{REPO}.git", repo)
            base_branch = run("git", "-C", repo, "rev-parse", "--abbrev-ref", "HEAD").strip()
            base = run("git", "-C", repo, "rev-parse", "HEAD").strip()
            archive = run("tar", "-C", repo, "-c", ".", text=False)
            exec_in(sandbox, f"mkdir work && tar -x -C work && git -C work checkout -q -b {branch}",
                    input=archive, text=False)
            log(key, f"copied {REPO}@{base[:8]} into the sandbox")

            run_agent(key, sandbox, PROMPT.format(number=number, title=issue["title"], body=issue.get("body") or ""))

            if exec_in(sandbox, f"git -C work rev-list --count {base}..HEAD").strip() == "0":
                gh.request("POST", f"/repos/{REPO}/issues/{number}/comments", {"body": "The agent made no commits."})
                return
            bundle = os.path.join(tmp, "agent.bundle")
            with open(bundle, "wb") as f:
                f.write(exec_in(sandbox, f"git -C work bundle create - {base}..HEAD", text=False))
            run("git", "-C", repo, "bundle", "verify", "-q", bundle)
            run("git", "-C", repo, "fetch", "-q", bundle, f"HEAD:refs/heads/{branch}")
            run("git", "-C", repo, *gh.git_auth(), "push", "-q", "--force", "origin", f"refs/heads/{branch}")
            log(key, f"pushed {branch}")

        pr = gh.request("POST", f"/repos/{REPO}/pulls", {
            "title": f"Fix #{number}: {issue['title']}", "head": branch, "base": base_branch,
            "body": PR_BODY.format(number=number, sandbox=sandbox)})
        log(key, f"PR open: {pr['html_url']}")
    except Exception as e:
        log(key, f"failed: {e}")
        try:
            gh.request("POST", f"/repos/{REPO}/issues/{number}/comments", {"body": f"The agent run failed: `{e}`"})
        except Exception as comment_error:
            log(key, f"could not comment: {comment_error}")
    finally:
        kubectl("delete", "-n", NS, "sandboxclaim", key, "--ignore-not-found", "--wait=false")
        try:
            gh.request("DELETE", f"/repos/{REPO}/issues/{number}/labels/{WORKING_LABEL}")
        except Exception:
            pass


def main():
    gh = GitHub()
    print(f"Watching {REPO} for issues labelled '{LABEL}'", flush=True)
    while True:
        try:
            for issue in gh.request("GET", f"/repos/{REPO}/issues?labels={LABEL}&state=open"):
                if "pull_request" in issue:
                    continue
                gh.request("DELETE", f"/repos/{REPO}/issues/{issue['number']}/labels/{LABEL}")
                gh.request("POST", f"/repos/{REPO}/issues/{issue['number']}/labels", {"labels": [WORKING_LABEL]})
                threading.Thread(target=handle_issue, args=(gh, issue), daemon=True).start()
        except Exception as e:
            print(f"poll: {e}", file=sys.stderr, flush=True)
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
