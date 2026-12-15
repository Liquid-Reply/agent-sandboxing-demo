import json
import sys
import time

try:
    d = json.load(sys.stdin)
    r = d.get("tool_response") or d.get("error")
    if isinstance(r, dict):
        r = (r.get("stdout") or r.get("stderr") or "") if "stdout" in r else r.get("output") or json.dumps(r)
    rec = {
        "t": time.time(),
        "event": d.get("hook_event_name"),
        "tool": d.get("tool_name"),
        "input": d.get("tool_input"),
        "response": None if r is None else str(r)[:6000],
        "prompt": d.get("prompt"),
        "message": (d.get("last_assistant_message") or "")[:2000] or None,
    }
    with open("/tmp/agent-events.jsonl", "a") as f:
        f.write(json.dumps(rec) + "\n")
except Exception:
    pass
