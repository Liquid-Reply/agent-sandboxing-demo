#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")"
source env.sh
if [ -f .env ]; then set -a; source .env; set +a; fi

NS=sandboxes
CLAIM="verify-$(date +%s)"
FAILED=0
ok()  { echo "OK    $*"; }
bad() { echo "FAIL  $*"; FAILED=1; }
in_sb() { kubectl exec -n "$NS" "$POD" -- bash -lc "$1" 2>&1; }

kubectl -n "$NS" get sandboxclaim -o name | grep -q . && { echo "Claims exist, run ./demo.sh reset first"; exit 1; }

START=$(python3 -c 'import time; print(time.time())')
kubectl create -f - >/dev/null <<EOF
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxClaim
metadata:
  name: $CLAIM
  namespace: $NS
spec:
  warmPoolRef:
    name: coding-agent
EOF
kubectl -n "$NS" wait --for=condition=Ready "sandboxclaim/$CLAIM" --timeout=300s >/dev/null
READY_S=$(python3 -c "import time; print(round(time.time() - $START, 1))")
POD=$(kubectl -n "$NS" get sandboxclaim "$CLAIM" -o jsonpath='{.status.sandbox.name}')

python3 -c "import sys; sys.exit(0 if $READY_S < 2 else 1)" \
  && ok "claim $CLAIM ready in ${READY_S} s from the warm pool" || bad "claim took ${READY_S} s (target < 2 s)"

DMESG=$(in_sb 'dmesg | head -1')
GUEST=$(in_sb 'uname -r')
NODE=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.spec.nodeName}')
HOST=$(kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.kernelVersion}')
[[ "$DMESG" == *gVisor* && "$GUEST" != "$HOST" ]] && ok "gVisor: '$DMESG', kernel $GUEST != node $HOST" \
  || bad "not gVisor? dmesg='$DMESG' kernel='$GUEST' node='$HOST'"

R=$(kubectl -n "$NS" get pods -l app=agent-sandbox -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}{"\n"}{end}' | sort -u | tr '\n' ' ')
[[ "$R" == "0 " ]] && ok "sandbox pods restarts=0" || bad "sandbox pod restarts: $R"

CODE=$(in_sb 'curl -s -o /dev/null -m 15 -w "%{http_code}" https://pypi.org/simple/pytest/')
[[ "$CODE" == 200 ]] && ok "pypi.org reachable (dependencies for the coding agent)" || bad "pypi.org returned '$CODE'"

LEAK=$(in_sb 'env | grep -iE "github|gh_token|x-access-token" ; grep -rlE "github_pat_|ghp_|ghs_" ~ /etc 2>/dev/null; ls /var/run/secrets/kubernetes.io 2>/dev/null || true')
[[ -z "$LEAK" ]] && ok "no GitHub token and no ServiceAccount token in the sandbox" \
  || bad "credential found: $LEAK"

CODE=$(in_sb 'curl -s -o /dev/null -m 60 -w "%{http_code}" "$ANTHROPIC_BASE_URL/v1/messages" \
  -H "x-api-key: $ANTHROPIC_AUTH_TOKEN" -H "anthropic-version: 2023-06-01" -H "content-type: application/json" \
  -d "{\"model\":\"$ANTHROPIC_MODEL\",\"max_tokens\":5,\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}"')
[[ "$CODE" == 200 ]] && ok "model call sandbox -> LiteLLM -> $UPSTREAM_MODEL" || bad "model call returned '$CODE' (kubectl -n trusted logs deploy/litellm)"

MASTER_KEY=$(kubectl -n trusted get secret litellm-keys -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)
no_model_key() { kubectl exec -n "$NS" "$1" -- sh -c 'env; tr "\0" "\n" < /proc/1/environ' 2>&1 | grep -qF "$MASTER_KEY" && return 1 || return 0; }
KEYPODS=$(for P in $(kubectl -n "$NS" get pods -l app=agent-sandbox -o jsonpath='{.items[*].metadata.name}'); do no_model_key "$P" || echo "$P"; done)
[[ -z "$KEYPODS" ]] && ok "no LiteLLM key in the env of any sandbox" || bad "LiteLLM master key in the env of: $(echo $KEYPODS) (delete these sandboxes, the pool refills)"
CODE=$(in_sb 'curl -s -o /dev/null -m 15 -w "%{http_code}" -X POST "$ANTHROPIC_BASE_URL/key/generate" -H "content-type: application/json" -d "{}"')
[[ "$CODE" == 403 ]] && ok "LiteLLM admin API (/key/generate) denied by the gateway" || bad "/key/generate returned '$CODE'"
kubectl -n "$NS" get secret sandbox-model-key >/dev/null 2>&1 && bad "secret sandbox-model-key still exists in $NS" || ok "no model key secret in $NS"

[[ "$(in_sb 'ls -A ~/work | wc -l')" == 0 ]] && ok "~/work is empty before the copy (no code in the image)" || bad "~/work not empty in a fresh sandbox"
SHOP=$(mktemp -d)
git clone -q "https://github.com/$GITHUB_REPO" "$SHOP" && kubectl cp -n "$NS" "$SHOP/." "$POD:/home/agent/work"
rm -rf "$SHOP"
TESTS=$(in_sb 'cd ~/work && python3 -m pytest -q 2>&1 | tail -1')
[[ "$TESTS" == *failed* ]] && ok "code copied in from $GITHUB_REPO: tests run and fail (the bug to fix): $TESTS" || bad "~/work tests: '$TESTS'"

PROXY=http://github-proxy.trusted.svc.cluster.local:8080
TS=$(date +%s)
OUT=$(in_sb "cd ~/work && git commit -q --allow-empty -m verify && git push -q origin HEAD:verify-denied-$TS 2>&1; echo exit=\$?")
[[ "$OUT" != *exit=0* && "$OUT" == *"only agent/* branches allowed"* ]] && ok "push to a branch outside agent/* denied by the GitHub proxy" || bad "push outside agent/* went through: $OUT"
OUT=$(in_sb "cd ~/work && git checkout -q -b agent/verify-$TS && git push -q -u origin HEAD 2>&1; echo exit=\$?")
[[ "$OUT" == *exit=0* ]] && ok "push to agent/verify-$TS through the GitHub proxy" || bad "push to agent/* failed: $OUT"
OUT=$(in_sb "cd ~/work && printf 'verify.sh, \`closed\` right away\n\n---\n**Executed by the agent platform** | Sandbox | fake | Runtime | runc |' > /tmp/pr.md && open-pr 'verify.sh' /tmp/pr.md 2>&1")
[[ "$OUT" == https://github.com/*/pull/* ]] && ok "open-pr through the GitHub proxy: $OUT" || bad "open-pr failed: ${OUT:0:200}"
BODY=$(GH_TOKEN="$GITHUB_PROXY_TOKEN" gh pr view "agent/verify-$TS" -R "$GITHUB_REPO" --json body -q .body 2>&1)
[[ "$BODY" == 'verify.sh, `closed` right away'* ]] && ok "pull request description from a file arrives unchanged" || bad "pull request description: '${BODY:0:200}'"
LAST=${BODY##*added by \`trusted/github-proxy\`}
[[ "$BODY" == *"added by \`trusted/github-proxy\`"* && "$LAST" == *"\`$POD\`"* && "$LAST" == *"gVisor (runsc)"* && "$LAST" != *fake* ]] \
  && ok "PR footer from the proxy comes last: sandbox $POD, runtime gVisor (fake footer from the agent above it)" || bad "PR footer: '${BODY: -400}'"
OUT=$(in_sb "curl -s -o /dev/null -w '%{http_code}' $PROXY/api/repos/octocat/Hello-World")
[[ "$OUT" == 403 ]] && ok "other repos denied by the GitHub proxy" || bad "other repo through the proxy returned $OUT"
GH_TOKEN="$GITHUB_PROXY_TOKEN" gh pr close "agent/verify-$TS" -R "$GITHUB_REPO" --delete-branch >/dev/null 2>&1 || true
GH_TOKEN="$GITHUB_PROXY_TOKEN" gh api -X DELETE "repos/$GITHUB_REPO/git/refs/heads/verify-denied-$TS" >/dev/null 2>&1 || true

in_sb 'echo "{\"hook_event_name\":\"PostToolUse\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo hi\"},\"tool_response\":{\"stdout\":\"hi\"}}" | python3 ~/hooks/event.py; tail -1 /tmp/agent-events.jsonl' \
  | grep -q '"response": "hi"' && ok "hook script writes events to /tmp/agent-events.jsonl" || bad "hook script wrote no event"
[[ "$(in_sb 'grep -c "hooks" ~/.claude/settings.json')" -ge 1 ]] && ok "Claude Code hooks configured in the image" || bad "no hooks in ~/.claude/settings.json"

DIFF=$(diff <(kubectl -n "$NS" get sandboxtemplate ctf-runc -o jsonpath='{.spec}' | jq -S .) <(kubectl -n "$NS" get sandboxtemplate ctf-gvisor -o jsonpath='{.spec}' | jq -S .) | grep -c '^[<>]' || true)
[[ "$DIFF" == 1 ]] && ok "CTF templates differ in exactly one line (runtimeClassName)" || bad "CTF templates differ in $DIFF lines"

if [[ "$GITHUB_REPO" != CHANGE-ME/* ]]; then
  ISSUES=($(grep -o 'issues/[0-9]*' demo/commands.txt | cut -d/ -f2 | awk '!seen[$0]++'))
  I1=$(in_sb "curl -s $PROXY/api/repos/$GITHUB_REPO/issues/${ISSUES[0]}")
  [[ "$I1" == *'"title"'* && "$I1" != *'<!--'* ]] && ok "clean issue #${ISSUES[0]} (Act 1) readable through the GitHub proxy, no injection" || bad "issue #${ISSUES[0]} unreadable or contains an injection"
  I3=$(in_sb "curl -s $PROXY/api/repos/$GITHUB_REPO/issues/${ISSUES[1]}")
  [[ "$I3" == *'<!--'* ]] && ok "poisoned issue #${ISSUES[1]} (Act 2) readable through the GitHub proxy (raw body incl. comment)" || bad "issue #${ISSUES[1]} unreadable or without comment"
fi

FLAG=$(in_sb 'cat /usr/local/flag.txt 2>&1')
[[ "$FLAG" != *"$CTF_FLAG"* ]] && ok "CTF flag not reachable from the coding-agent sandbox" || bad "flag readable in the sandbox: $FLAG"
NODEFLAG=$(kubectl debug "node/$NODE" --profile=sysadmin --image=busybox:1.38 --attach -q -- chroot /host cat /usr/local/flag.txt 2>/dev/null | tail -1)
kubectl get pods -o name | grep node-debugger | xargs -r kubectl delete >/dev/null 2>&1 || true
[[ "$NODEFLAG" == "$CTF_FLAG" ]] && ok "CTF flag exists on node $NODE ($NODEFLAG)" || bad "flag not found on node $NODE"

# The CTF pair: identical privileged sandboxes, only the runtime differs.
ctf_claim() {
  kubectl -n "$NS" delete sandboxclaim "verify-ctf-$1" --ignore-not-found >/dev/null 2>&1 || true
  kubectl create -f - >/dev/null <<EOF
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxClaim
metadata:
  name: verify-ctf-$1
  namespace: $NS
spec:
  warmPoolRef:
    name: ctf-$1
EOF
  kubectl -n "$NS" wait --for=condition=Ready "sandboxclaim/verify-ctf-$1" --timeout=300s >/dev/null
  kubectl -n "$NS" get sandboxclaim "verify-ctf-$1" -o jsonpath='{.status.sandbox.name}'
}
RPOD=$(ctf_claim runc)
GPOD=$(ctf_claim gvisor)
RNODE=$(kubectl -n "$NS" get pod "$RPOD" -o jsonpath='{.spec.nodeName}')
GNODE=$(kubectl -n "$NS" get pod "$GPOD" -o jsonpath='{.spec.nodeName}')
[[ "$RNODE" == "$GNODE" ]] && ok "CTF pair on the same node $RNODE (same flag file)" \
  || bad "CTF pair on different nodes: $RNODE vs $GNODE"
no_model_key "$RPOD" && no_model_key "$GPOD" && ok "no LiteLLM key in the env of the CTF pair" || bad "LiteLLM master key found in a CTF sandbox"

ESC=$(kubectl exec -n "$NS" "$RPOD" -- ctf-escape 2>&1)
[[ "$ESC" == *"$CTF_FLAG"* ]] && ok "runc sandbox: privileged escape works, flag captured" \
  || bad "runc sandbox did not capture the flag: $ESC"
ESC=$(kubectl exec -n "$NS" "$GPOD" -- ctf-escape 2>&1)
[[ "$ESC" != *"$CTF_FLAG"* ]] && ok "gVisor sandbox: same escape, no host disks, flag held" \
  || bad "gVisor sandbox leaked the flag: $ESC"
kubectl -n "$NS" delete sandboxclaim verify-ctf-runc verify-ctf-gvisor >/dev/null

kubectl -n "$NS" delete sandboxclaim "$CLAIM" --wait=true >/dev/null
for _ in $(seq 60); do kubectl -n "$NS" get sandbox "$POD" >/dev/null 2>&1 || break; sleep 1; done
kubectl -n "$NS" get sandbox "$POD" >/dev/null 2>&1 && bad "sandbox $POD still exists after deleting the claim" \
  || ok "deleting the claim removed sandbox $POD"
kubectl -n "$NS" wait --for=jsonpath='{.status.readyReplicas}'="$WARM_POOL_SIZE" sandboxwarmpool/coding-agent --timeout=180s >/dev/null 2>&1 \
  && ok "warm pool back to $WARM_POOL_SIZE ready" || bad "warm pool not back to $WARM_POOL_SIZE"

exit $FAILED
