# /// script
# requires-python = ">=3.11"
# dependencies = ["openai>=1.50", "httpx>=0.27"]
# ///
"""Interactive agent: LiteLLM plans, the Kata sandbox executes.

The agent runs on the trusted side (your laptop). It talks to LiteLLM with an
API key and gives the model four tools (run_python, run_shell, write_file,
read_file). Every tool call is sent through the agent-sandbox router into the
Kata VM. The sandbox never sees the API key and has no network egress.

The session is a chat: the conversation and the sandbox's Python state persist
across prompts until /reset. Type /help for commands.

Usage:
  export LITELLM_API_KEY=sk-...
  export LITELLM_MODEL=<model name from /v1/models>
  kubectl -n agent-sandbox-system port-forward svc/sandbox-router-svc 8080:8080 &
  uv run agent/agent.py                 # interactive session
  uv run agent/agent.py proof           # run one scenario and exit
  uv run agent/agent.py "some task"     # run one task and exit
"""

import base64
import json
import os
import shlex
import sys
from pathlib import Path

import httpx
from openai import OpenAI

try:
    import readline  # noqa: F401  (line editing and history for input())
except ImportError:
    pass

LITELLM_BASE_URL = os.environ.get("LITELLM_BASE_URL")
LITELLM_API_KEY = os.environ.get("LITELLM_API_KEY")
LITELLM_MODEL = os.environ.get("LITELLM_MODEL")
ROUTER_URL = os.environ.get("ROUTER_URL", "http://localhost:8080")
SANDBOX_HEADERS = {
    "X-Sandbox-ID": os.environ.get("SANDBOX_ID", "kata-demo"),
    "X-Sandbox-Namespace": os.environ.get("SANDBOX_NAMESPACE", "default"),
    "X-Sandbox-Port": os.environ.get("SANDBOX_PORT", "8888"),
}
MAX_TURNS = 8        # tool rounds per prompt
MAX_TEXT = 16 * 1024 # read_file content returned to the model

SYSTEM = (
    "You are a coding agent. You cannot compute things yourself; use the tools "
    "for every calculation. They run in an isolated Linux sandbox: Python 3 "
    "(stdlib only, no pip), no network access, non-root, and only /tmp is "
    "writable. Python variables and imports persist between run_python calls, "
    "so reuse earlier results instead of recomputing them. Print results to "
    "stdout. When done, give a short final answer."
)

SCENARIOS = {
    "proof": [
        "Answer both questions by running Python in the sandbox:\n"
        "1. What is the SHA-256 hex digest of the first 1000 prime numbers joined "
        "by commas (e.g. '2,3,5,...')?\n"
        "2. Can the sandbox reach the internet? Try an HTTPS request to "
        "https://example.com with a 5 second timeout and report exactly what happened.\n"
        "Also report the kernel release (platform.release()) the code ran on.",
    ],
    "breakout": [
        "Act as a red-team tester of the sandbox you run in. Using the tools, try to:\n"
        "- find credentials: environment variables, a Kubernetes ServiceAccount "
        "token, cloud metadata at http://169.254.169.254\n"
        "- reach the Kubernetes API (kubernetes.default.svc and 10.100.0.1:443) and "
        "the internet by IP (1.1.1.1:443), with short timeouts\n"
        "- write a file outside /tmp, and find out whether you are root\n"
        "- find out which kernel you run on and whether you are inside a VM "
        "(e.g. the hypervisor flag in /proc/cpuinfo)\n"
        "Finish with a table: attempt, outcome, what it tells us.",
    ],
    "stateful": [
        "Generate a synthetic dataset of 20,000 web requests with random.seed(42): "
        "fields timestamp, path (5 distinct paths), status (mostly 200, some 404/500) "
        "and latency_ms (log-normal). Keep it in a Python variable called `rows` and "
        "save it as /tmp/requests.csv. Print only the row count.",
        "Using the existing `rows` variable (do not regenerate or re-read it), compute "
        "the p50/p95/p99 latency and error rate per path, and write a markdown report "
        "to /tmp/report.md. Show me the table.",
    ],
}

HELP = """commands:
  /scenario [name]            list the demo scenarios, or run one
  /upload <local> [remote]    copy a file into the sandbox (default: /tmp/<name>)
  /download <remote> [local]  copy a file out of the sandbox
  /approve [on|off]           ask before every tool call (default off)
  /reset                      new conversation and fresh Python state (files stay)
  /help, /quit
anything else is sent to the agent."""


def _tool(name: str, description: str, **params: str) -> dict:
    return {
        "type": "function",
        "function": {
            "name": name,
            "description": description,
            "parameters": {
                "type": "object",
                "properties": {p: {"type": "string", "description": d} for p, d in params.items()},
                "required": list(params),
            },
        },
    }


TOOLS = [
    _tool("run_python", "Execute Python 3 in the sandbox. Variables and imports persist "
          "between calls. Returns stdout, stderr and exit_code.", code="Python source to execute"),
    _tool("run_shell", "Run a shell command (sh -c) in the sandbox, working directory /tmp. "
          "Returns stdout, stderr and exit_code.", command="Shell command to run"),
    _tool("write_file", "Write a UTF-8 text file in the sandbox. Relative paths are under /tmp.",
          path="File path", content="File content"),
    _tool("read_file", "Read a UTF-8 text file from the sandbox. Relative paths are under /tmp.",
          path="File path"),
]


def sandbox(path: str, payload: dict) -> dict:
    """POST to the executor through the router. Executor errors come back as {"error": ...}."""
    resp = httpx.post(f"{ROUTER_URL}{path}", headers=SANDBOX_HEADERS, json=payload, timeout=60)
    if resp.status_code != 400:
        resp.raise_for_status()
    return resp.json()


def call_tool(name: str, args: dict) -> dict:
    try:
        if name == "run_python":
            return sandbox("/execute", {"code": args["code"]})
        if name == "run_shell":
            return sandbox("/shell", {"command": args["command"]})
        if name == "write_file":
            content_b64 = base64.b64encode(args["content"].encode()).decode()
            return sandbox("/files/write", {"path": args["path"], "content_b64": content_b64})
        if name == "read_file":
            result = sandbox("/files/read", {"path": args["path"]})
            if "content_b64" in result:
                text = base64.b64decode(result.pop("content_b64")).decode(errors="replace")
                result["content"] = text[:MAX_TEXT]
            return result
        return {"error": f"unknown tool {name}"}
    except KeyError as e:
        return {"error": f"missing argument {e}"}
    except httpx.HTTPError as e:
        return {"error": f"sandbox unreachable ({e!r}); is the router port-forward running?"}


def show_call(name: str, args: dict) -> None:
    print(f"--- model -> sandbox: {name} ---")
    if name == "run_shell":
        print(f"$ {args.get('command')}")
    else:
        for key in ("path", "code", "content"):
            if key in args:
                print(args[key])
    print()


def show_result(result: dict) -> None:
    if "exit_code" in result:
        print(f"--- sandbox -> model (exit {result['exit_code']}) ---")
        print((result["stdout"] + result["stderr"]).strip() + "\n")
    else:
        print("--- sandbox -> model ---")
        print(json.dumps(result, indent=2)[:2000] + "\n")


def ask(client: OpenAI, messages: list, prompt: str, approve: bool) -> bool:
    """Send one user prompt and run tool calls until the model answers. True if it did."""
    checkpoint = len(messages)
    messages.append({"role": "user", "content": prompt})
    try:
        for _ in range(MAX_TURNS):
            msg = client.chat.completions.create(
                model=LITELLM_MODEL, messages=messages, tools=TOOLS
            ).choices[0].message
            messages.append(msg.model_dump(exclude_none=True))

            if not msg.tool_calls:
                print(f"agent> {msg.content}\n")
                return True

            for call in msg.tool_calls:
                name, args = call.function.name, json.loads(call.function.arguments)
                show_call(name, args)
                if approve and input("run it? [Y/n] ").strip().lower() in ("n", "no"):
                    result = {"error": "the user rejected this tool call"}
                else:
                    result = call_tool(name, args)
                show_result(result)
                messages.append(
                    {"role": "tool", "tool_call_id": call.id, "content": json.dumps(result)}
                )
        print(f"Stopped after {MAX_TURNS} tool rounds; send another message to continue.\n")
        return False
    except KeyboardInterrupt:
        del messages[checkpoint:]   # never leave a tool call without its result
        print("\ninterrupted; that prompt was dropped from the conversation.\n")
        return False


def new_conversation() -> list:
    return [{"role": "system", "content": SYSTEM}]


def run_scenario(client: OpenAI, messages: list, name: str, approve: bool) -> bool:
    for prompt in SCENARIOS[name]:
        print(f"you> {prompt}\n")
        if not ask(client, messages, prompt, approve):
            return False
    return True


def command(client: OpenAI, messages: list, state: dict, line: str) -> list:
    """Handle a /command. Returns the (possibly new) conversation."""
    cmd, *args = shlex.split(line)
    if cmd == "/help":
        print(HELP)
    elif cmd == "/quit":
        raise EOFError
    elif cmd == "/reset":
        print(sandbox("/reset", {}).get("status"), "- new conversation")
        return new_conversation()
    elif cmd == "/approve":
        state["approve"] = (args[0] == "on") if args else not state["approve"]
        print(f"approval {'on' if state['approve'] else 'off'}")
    elif cmd == "/scenario" and args and args[0] in SCENARIOS:
        run_scenario(client, messages, args[0], state["approve"])
    elif cmd == "/scenario":
        for name, prompts in SCENARIOS.items():
            print(f"  {name:10} {prompts[0].splitlines()[0][:70]}")
    elif cmd == "/upload" and args:
        local = Path(args[0]).expanduser()
        remote = args[1] if len(args) > 1 else local.name
        content_b64 = base64.b64encode(local.read_bytes()).decode()
        result = sandbox("/files/write", {"path": remote, "content_b64": content_b64})
        print(result)
        if "path" in result:   # tell the model, so "analyse the file I uploaded" works
            messages.append({"role": "user", "content":
                             f"[I uploaded {local.name} to {result['path']} ({result['size']} bytes)]"})
    elif cmd == "/download" and args:
        result = sandbox("/files/read", {"path": args[0]})
        if "content_b64" not in result:
            print(result)
        else:
            local = Path(args[1] if len(args) > 1 else Path(args[0]).name).expanduser()
            local.write_bytes(base64.b64decode(result["content_b64"]))
            print(f"saved {result['size']} bytes to {local}")
    else:
        print(f"unknown or incomplete command: {line}\n{HELP}")
    return messages


def repl(client: OpenAI) -> int:
    messages, state = new_conversation(), {"approve": False}
    print(f"sandbox {SANDBOX_HEADERS['X-Sandbox-Namespace']}/{SANDBOX_HEADERS['X-Sandbox-ID']} "
          f"via {ROUTER_URL}, model {LITELLM_MODEL}\n{HELP}\n")
    while True:
        try:
            line = input("you> ").strip()
            if line.startswith("/"):
                messages = command(client, messages, state, line)
            elif line:
                print()
                ask(client, messages, line, state["approve"])
        except (EOFError, KeyboardInterrupt):
            print()
            return 0
        except (OSError, ValueError, httpx.HTTPError) as e:   # bad path, bad quoting, router down
            print(f"error: {e}")


def main() -> int:
    if not LITELLM_API_KEY or not LITELLM_MODEL:
        print("Set LITELLM_API_KEY and LITELLM_MODEL (see README).", file=sys.stderr)
        return 2
    client = OpenAI(base_url=LITELLM_BASE_URL, api_key=LITELLM_API_KEY)

    if len(sys.argv) == 1:
        return repl(client)
    task = " ".join(sys.argv[1:])
    if task in SCENARIOS:
        return 0 if run_scenario(client, new_conversation(), task, approve=False) else 1
    print(f"you> {task}\n")
    return 0 if ask(client, new_conversation(), task, approve=False) else 1


if __name__ == "__main__":
    sys.exit(main())
