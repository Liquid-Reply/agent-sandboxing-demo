import json
import sys
import time

try:
    d = json.load(sys.stdin)
    r = d.get("tool_response")
    if isinstance(r, dict):
        r = r.get("stdout") or r.get("output") or json.dumps(r)
    rec = {
        "t": time.time(),
        "event": d.get("hook_event_name"),
        "tool": d.get("tool_name"),
        "input": d.get("tool_input"),
        "response": None if r is None else str(r)[:6000],
        "prompt": d.get("prompt"),
    }
    with open("/tmp/agent-events.jsonl", "a") as f:
        f.write(json.dumps(rec) + "\n")
except Exception:
    pass
