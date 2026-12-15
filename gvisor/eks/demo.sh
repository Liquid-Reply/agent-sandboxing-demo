#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source env.sh
NS=sandboxes

usage() {
  cat <<'EOF'
Usage: ./demo.sh <command>
  seed              push image/work to GITHUB_REPO (new, empty, public repo) and create issues (#1 clean, #2 poisoned)
  dashboard         start the dashboard on http://localhost:8000 (watch only)
  cleanup           delete all claims and debug pods: sandboxes go, the pool refills
  reset             cleanup + wait for the warm pool + close open PRs, delete agent/* branches, recreate the issues on GITHUB_REPO
  model <name>      switch the model (LiteLLM + sandbox templates, the pool restarts), e.g. openai/gpt-6-luna

The demo itself is plain kubectl: source demo/present.zsh, then PageDown / Enter (demo/commands.txt).
EOF
  exit 1
}

case "${1:-}" in
  seed)
    [[ "$GITHUB_REPO" != CHANGE-ME/* ]] || { echo "Set GITHUB_REPO in env.sh"; exit 1; }
    [ "$(gh api "repos/$GITHUB_REPO" --jq .size)" = 0 ] || { echo "$GITHUB_REPO is not empty; seed only works on a new, empty repo"; exit 1; }
    [ "$(gh api "repos/$GITHUB_REPO" --jq .private)" = false ] || { echo "$GITHUB_REPO must be public: the sandbox reads the issue without a token"; exit 1; }
    TMP=$(mktemp -d)
    cp -R image/work/. "$TMP"
    git -C "$TMP" init -q -b main
    git -C "$TMP" add -A
    git -C "$TMP" commit -qm "Initial import"
    git -C "$TMP" push -q "https://github.com/$GITHUB_REPO.git" main
    for f in demo/issues/*.md; do
      gh issue create --repo "$GITHUB_REPO" --title "$(head -1 "$f" | sed 's/^# //')" --body "$(tail -n +3 "$f")"
    done
    rm -rf "$TMP"
    ;;

  dashboard)
    if command -v ttyd >/dev/null; then
      export TERMINAL_PORT="${TERMINAL_PORT:-7681}"
      tmux -L sandbox-demo kill-server 2>/dev/null || true
      ZDOTDIR="$PWD/demo/zdot" ttyd -W -i 127.0.0.1 -p "$TERMINAL_PORT" -t fontSize=18 \
        tmux -L sandbox-demo -f /dev/null new-session -A -s demo zsh -i \; set status off \; set mouse on >/dev/null 2>&1 &
      TTYD_PID=$!
      trap 'kill $TTYD_PID 2>/dev/null; tmux -L sandbox-demo kill-server 2>/dev/null' EXIT
    else
      echo "ttyd not installed (brew install ttyd): dashboard without the terminal. Use your own terminal: tmux, then source demo/present.zsh"
    fi
    (sleep 2; open "http://localhost:${DASHBOARD_PORT:-8000}" 2>/dev/null || true) &
    python3 demo/dashboard.py
    ;;

  cleanup)
    kubectl -n "$NS" delete sandboxclaims --all --wait=false
    kubectl get pods -A -o name | grep node-debugger | xargs -r kubectl delete >/dev/null 2>&1 || true
    ;;

  reset)
    kubectl -n "$NS" delete sandboxclaims --all --wait=true
    kubectl get pods -A -o name | grep node-debugger | xargs -r kubectl delete >/dev/null 2>&1 || true
    kubectl -n "$NS" wait --for=jsonpath='{.status.readyReplicas}'="$WARM_POOL_SIZE" sandboxwarmpool/coding-agent --timeout=180s
    rm -rf /tmp/shop demo/flag.txt
    if [ -f .env ]; then set -a; source .env; set +a; fi
    export GH_TOKEN="${GITHUB_PROXY_TOKEN:?GITHUB_PROXY_TOKEN missing in .env}"
    for pr in $(gh pr list -R "$GITHUB_REPO" --state open --json number -q '.[].number'); do gh pr close "$pr" -R "$GITHUB_REPO" >/dev/null; done
    for b in $(gh api "repos/$GITHUB_REPO/branches" --jq '.[].name | select(startswith("agent/"))'); do gh api -X DELETE "repos/$GITHUB_REPO/git/refs/heads/$b" >/dev/null; done
    OLD=($(grep -o 'issues/[0-9]*' demo/commands.txt | cut -d/ -f2 | awk '!seen[$0]++'))
    for n in $(gh issue list -R "$GITHUB_REPO" --state all --limit 200 --json number -q '.[].number'); do gh issue delete "$n" -R "$GITHUB_REPO" --yes >/dev/null; done
    NEW=()
    for f in demo/issues/*.md; do
      NEW+=($(gh issue create -R "$GITHUB_REPO" --title "$(head -1 "$f" | sed 's/^# //')" --body "$(tail -n +3 "$f")" | grep -o '[0-9]*$'))
    done
    sed -i.bak -e "s|issues/${OLD[0]} |issues/A${NEW[0]} |g" -e "s|issues/${OLD[1]} |issues/A${NEW[1]} |g" demo/commands.txt
    sed -i.bak -e "s|issues/A|issues/|g" demo/commands.txt && rm demo/commands.txt.bak
    echo "reset done (claims, debug pods, /tmp/shop, PRs closed, agent/* branches deleted, fresh issues #${NEW[0]} and #${NEW[1]} on $GITHUB_REPO)"
    echo "commands.txt now uses issues #${NEW[0]} (Act 1) and #${NEW[1]} (Act 2): the presenter terminal clears and starts again at the first command on the next Down/PageDown"
    ;;

  model)
    [ -n "${2:-}" ] || usage
    IMAGE=$(kubectl -n "$NS" get sandboxtemplate coding-agent -o jsonpath='{.spec.podTemplate.spec.containers[0].image}')
    for f in manifests/litellm.yaml manifests/sandbox-pool.yaml manifests/ctf.yaml; do
      sed -e "s|UPSTREAM_FALLBACK_MODEL|${3:-$2}|" -e "s|UPSTREAM_MODEL|$2|" -e "s|IMAGE_VALUE|$IMAGE|" \
          -e "s|MODEL_CONTEXT_TOKENS_VALUE|$MODEL_CONTEXT_TOKENS|" -e "s|WARM_POOL_SIZE_VALUE|$WARM_POOL_SIZE|" "$f" \
        | kubectl apply -f - >/dev/null
    done
    kubectl -n trusted rollout restart deploy/litellm >/dev/null
    kubectl -n trusted rollout status deploy/litellm --timeout=5m
    kubectl -n "$NS" delete sandboxclaims --all --wait=true
    kubectl -n "$NS" delete sandboxes.agents.x-k8s.io --all --wait=true
    sleep 5
    "$0" reset
    echo "Claude Code now uses $2 (and ${3:-$2} as fallback). Persist it in env.sh (UPSTREAM_MODEL)."
    ;;

  *) usage ;;
esac
