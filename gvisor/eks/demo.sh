#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source env.sh
NS=sandboxes

usage() {
  cat <<'EOF'
Usage: ./demo.sh <command>
  seed              push image/work to GITHUB_REPO (new, empty, public repo) and create the poisoned issue
  dashboard         start the dashboard on http://localhost:8000 (watch only)
  cleanup           delete all claims and debug pods: sandboxes go, the pool refills
  reset             cleanup + wait until the warm pool is full again
  model <name>      switch the upstream LiteLLM model, e.g. openai/gpt-6-luna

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
      ZDOTDIR="$PWD/demo/zdot" ttyd -W -i 127.0.0.1 -p "$TERMINAL_PORT" -t fontSize=18 zsh -i >/dev/null 2>&1 &
      trap 'kill $! 2>/dev/null' EXIT
    else
      echo "ttyd not installed (brew install ttyd): dashboard without the terminal. Use your own terminal: source demo/present.zsh"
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
    echo "reset done"
    ;;

  model)
    [ -n "${2:-}" ] || usage
    sed -e "s|UPSTREAM_FALLBACK_MODEL|${3:-$2}|" -e "s|UPSTREAM_MODEL|$2|" manifests/litellm.yaml | kubectl apply -f - >/dev/null
    kubectl -n trusted rollout restart deploy/litellm >/dev/null
    kubectl -n trusted rollout status deploy/litellm --timeout=5m
    echo "LiteLLM now serves $2 as claude-sonnet-5-5 (and ${3:-$2} as fallback). Persist it in env.sh (UPSTREAM_MODEL)."
    ;;

  *) usage ;;
esac
