#!/usr/bin/env bash
# Run after Step 7 (sandbox deployed) with the router port-forward running (Step 8).
# Proves the demo's security properties in ~30s. Every line should say OK.
set -uo pipefail

ROUTER_URL="${ROUTER_URL:-http://localhost:8080}"
ok()   { echo "OK    $*"; }
fail() { echo "FAIL  $*"; FAILED=1; }
FAILED=0

# 1. VM isolation: guest kernel differs from host kernel
GUEST=$(kubectl exec kata-demo -- uname -r 2>/dev/null)
HOST=$(kubectl get node -l workload=sandbox -o jsonpath='{.items[0].status.nodeInfo.kernelVersion}')
[[ -n "$GUEST" && "$GUEST" != "$HOST" ]] && ok "Kata guest kernel $GUEST != host $HOST" \
  || fail "guest='$GUEST' host='$HOST' (identical or empty => not running in Kata)"

# 2. Restarts: Kata pods should be stable
R=$(kubectl get pod kata-demo -o jsonpath='{.status.containerStatuses[0].restartCount}')
[[ "$R" == "0" ]] && ok "kata-demo restarts=0" || fail "kata-demo restarts=$R"

# 3. Egress by IP (bypasses DNS, so this tests the NetworkPolicy, not just missing DNS)
OUT=$(kubectl exec kata-demo -- python -c "
import socket
for h,p in [('1.1.1.1',443),('169.254.169.254',80),('10.100.0.10',53)]:
    s=socket.socket(); s.settimeout(4)
    try: s.connect((h,p)); print(h,p,'OPEN')
    except Exception: print(h,p,'blocked')
" 2>&1)
grep -q OPEN <<<"$OUT" && fail "egress open: $(grep OPEN <<<"$OUT" | tr '\n' ' ')" \
  || ok "egress blocked (internet, IMDS, cluster DNS)"

# 4. Ingress from a non-router pod must time out
IP=$(kubectl get pod kata-demo -o jsonpath='{.status.podIP}')
kubectl delete pod netpol-probe --ignore-not-found >/dev/null 2>&1
kubectl run netpol-probe --restart=Never --image=busybox:1.38 --command -- \
  sh -c "wget -qO- -T 4 http://$IP:8888/ >/dev/null && echo REACHED || echo BLOCKED" >/dev/null
kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/netpol-probe --timeout=60s >/dev/null 2>&1
PROBE=$(kubectl logs netpol-probe 2>/dev/null); kubectl delete pod netpol-probe --wait=false >/dev/null 2>&1
[[ "$PROBE" == *BLOCKED* ]] && ok "ingress from non-router pod blocked" || fail "ingress probe: '$PROBE'"

# 5. Router path works, runs non-root, no SA token
RESP=$(curl -s -m 10 -H "X-Sandbox-ID: kata-demo" -H "X-Sandbox-Namespace: default" -H "X-Sandbox-Port: 8888" \
  -d '{"code":"import os;print(os.getuid(), os.path.exists(\"/var/run/secrets/kubernetes.io\"))"}' \
  "$ROUTER_URL/execute")
[[ "$RESP" == *'"65534 False\n"'* ]] && ok "router -> sandbox works, uid 65534, no SA token" \
  || fail "router response: '${RESP:-<none>}' (is the port-forward running?)"

exit $FAILED
