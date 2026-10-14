#!/usr/bin/env bash
# Demo helpers. Usage: ./demo.sh open|check|node-ps|reset
set -euo pipefail
cd "$(dirname "$0")"
source env.sh
SB=sandbox-example
URL="http://localhost:8080/router/default/$SB/13337/"
in_sb() { kubectl exec "$SB" -- bash -lc "$1"; }

case "${1:-}" in
  open)      # VS Code in the browser, through the router's path routing
    open "$URL" 2>/dev/null || echo "$URL"
    ;;

  check)     # Is everything in its starting state? Fails loudly if not.
    fail=0
    ok()  { echo "OK    $*"; }
    bad() { echo "FAIL  $*"; fail=1; }
    code=$(curl -s -o /dev/null -w '%{http_code}' "${URL}healthz" || true)
    [ "$code" = 200 ] && ok "VS Code via router path ($URL)" || bad "router path returned $code"
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "X-Sandbox-ID: $SB" -H 'X-Sandbox-Port: 13337' \
      http://localhost:8080/healthz || true)
    [ "$code" = 200 ] && ok "VS Code via router headers (step 3)" || bad "router headers returned $code"
    in_sb '! command -v python3' >/dev/null && ok "no python3 in the image" || bad "python3 is installed: run ./demo.sh reset"
    [ "$(in_sb 'git -C ~/pricing log --format=%s')" = "Initial import" ] && [ -z "$(in_sb 'git -C ~/pricing status --porcelain')" ] \
      && ok "pricing project untouched" || bad "project was changed: run ./demo.sh reset"
    in_sb 'test -f ~/.claude.json' && ok "Claude Code first-run dialogs pre-answered" || bad "~/.claude.json missing"
    code=$(in_sb 'curl -s -o /dev/null -w "%{http_code}" "$ANTHROPIC_BASE_URL/v1/messages" \
      -H "x-api-key: $ANTHROPIC_AUTH_TOKEN" -H "anthropic-version: 2023-06-01" -H "content-type: application/json" \
      -d "{\"model\":\"$ANTHROPIC_MODEL\",\"max_tokens\":5,\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}"' || true)
    [ "$code" = 200 ] && ok "model call sandbox -> LiteLLM -> upstream" || bad "model call returned $code (kubectl -n litellm logs deploy/litellm)"
    [ "$fail" = 0 ] || exit 1
    ;;

  node-ps)   # Step 2: the sandbox's processes exist inside gVisor only, not on the node
    NODE="$CLUSTER_NAME-control-plane"
    show() { printf '\n\033[1m$ %s\033[0m\n' "$1"; eval "$1"; }
    # Inside the sandbox: code-server, bash, (claude)
    show "kubectl exec $SB -- ps -eo pid,user,args | cut -c1-100"
    # On the node: LiteLLM (a normal container) shows up, the sandbox's processes don't
    show "docker exec $NODE ps -eo pid,args | grep -E 'litellm|code-server|claude' | cut -c1-100"
    # What the node runs for the sandbox instead: gVisor
    show "docker exec $NODE ps -eo comm | grep -E 'runsc|gvisor_sentry' | sort | uniq -c"
    ;;

  reset)     # Fresh sandbox. Deleting the Sandbox also deletes its pod, Service and PVC.
    kubectl delete sandbox "$SB" --ignore-not-found --wait
    kubectl apply -f manifests/sandbox.yaml
    kubectl wait --for=condition=Ready "sandbox/$SB" --timeout=5m
    "$0" check
    ;;

  *) sed -n '2p' "$0"; exit 1 ;;
esac
