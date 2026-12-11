#!/usr/bin/env bash
# Local stand-in for the EKS cluster: a kind cluster with gVisor, the same manifests, the same image.
# ./local.sh up | down.  Uses gvisor/eks/.kubeconfig only, other kube contexts stay untouched.
# Limit: the "node disk" is a container filesystem here, so the privileged runc sandbox cannot
# capture the flag (it can on EKS, where the flag sits on a real block device).
set -euo pipefail
cd "$(dirname "$0")"
source env.sh
LOCAL_CLUSTER="gvisor-eks-local"
NODE="$LOCAL_CLUSTER-control-plane"
IMAGE="claude-sandbox-eks:local"

step() { printf '\n==> %s\n' "$*"; }
render() {
  sed -e "s|UPSTREAM_FALLBACK_MODEL|$UPSTREAM_FALLBACK_MODEL|" -e "s|UPSTREAM_MODEL|$UPSTREAM_MODEL|" \
      -e "s|IMAGE_VALUE|$IMAGE|" -e "s|MODEL_CONTEXT_TOKENS_VALUE|$MODEL_CONTEXT_TOKENS|" -e "s|WARM_POOL_SIZE_VALUE|$WARM_POOL_SIZE|" "$1"
}

case "${1:-}" in
  up)
    if [ -f .env ]; then set -a; source .env; set +a; elif [ -f ../kind/.env ]; then set -a; source ../kind/.env; set +a; fi
    : "${UPSTREAM_API_KEY:?put UPSTREAM_API_KEY=sk-... into $(pwd)/.env (or gvisor/kind/.env)}"
    : "${UPSTREAM_API_BASE:?put UPSTREAM_API_BASE=https://... into $(pwd)/.env (or gvisor/kind/.env)}"

    step "gVisor $GVISOR_RELEASE (shared with ../kind)"
    ARCH=$(docker info --format '{{.Architecture}}')
    BIN="../kind/.bin/$GVISOR_RELEASE-$ARCH"
    if [ ! -x "$BIN/runsc" ]; then
      mkdir -p "$BIN"
      url="https://storage.googleapis.com/gvisor/releases/release/$GVISOR_RELEASE/$ARCH/gvisor.tar.bz2"
      curl -fsSL -o "$BIN/gvisor.tar.bz2" "$url"
      curl -fsSL -o "$BIN/gvisor.tar.bz2.sha512" "$url.sha512"
      (cd "$BIN" && shasum -a 512 -c gvisor.tar.bz2.sha512 && tar xjf gvisor.tar.bz2 && rm gvisor.tar.bz2*)
    fi

    step "kind cluster $LOCAL_CLUSTER"
    kind get clusters | grep -qx "$LOCAL_CLUSTER" || kind create cluster --config local/kind-config.yaml --kubeconfig "$KUBECONFIG"
    kind export kubeconfig --name "$LOCAL_CLUSTER" --kubeconfig "$KUBECONFIG" >/dev/null
    docker cp "$BIN/runsc" "$NODE:/usr/local/bin/runsc"
    docker cp "$BIN/containerd-shim-runsc-v1" "$NODE:/usr/local/bin/containerd-shim-runsc-v1"
    docker cp "$BIN/gvisor-bin" "$NODE:/usr/local/bin/"
    docker cp ../kind/runsc.toml "$NODE:/etc/containerd/runsc.toml"
    kubectl label node "$NODE" workload=sandbox --overwrite >/dev/null
    docker exec "$NODE" sh -c 'T=$(mktemp -d); mount /dev/vda1 "$T"; mkdir -p "$T/usr/local"; printf "%s\n" "$1" > "$T/usr/local/flag.txt"; chmod 600 "$T/usr/local/flag.txt"; umount "$T"; rmdir "$T"' sh "$CTF_FLAG"
    kubectl apply -f manifests/base.yaml

    step "agent-sandbox $AGENT_SANDBOX_VERSION"
    kubectl apply --server-side -f \
      "https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$AGENT_SANDBOX_VERSION/sandbox-with-extensions.yaml" >/dev/null
    kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller --timeout=3m

    step "Sandbox image"
    docker build -q -t "$IMAGE" image
    kind load docker-image "$IMAGE" --name "$LOCAL_CLUSTER"

    step "Secrets and LiteLLM"
    MASTER_KEY=$(kubectl -n trusted get secret litellm-keys -o jsonpath='{.data.LITELLM_MASTER_KEY}' 2>/dev/null | base64 -d || true)
    MASTER_KEY=${MASTER_KEY:-sk-local-$(openssl rand -hex 16)}
    kubectl -n trusted create secret generic litellm-keys --dry-run=client -o yaml \
      --from-literal=UPSTREAM_API_BASE="$UPSTREAM_API_BASE" \
      --from-literal=UPSTREAM_API_KEY="$UPSTREAM_API_KEY" \
      --from-literal=LITELLM_MASTER_KEY="$MASTER_KEY" | kubectl apply -f - >/dev/null
    kubectl -n sandboxes create secret generic sandbox-model-key --dry-run=client -o yaml \
      --from-literal=key="$MASTER_KEY" | kubectl apply -f - >/dev/null
    render manifests/litellm.yaml | kubectl apply -f -
    kubectl -n trusted rollout restart deploy/litellm >/dev/null
    kubectl -n trusted rollout status deploy/litellm --timeout=5m

    step "Warm pool of $WARM_POOL_SIZE and the CTF pair"
    render manifests/sandbox-pool.yaml | kubectl apply -f -
    render manifests/ctf.yaml | kubectl apply -f -
    kubectl -n sandboxes wait --for=jsonpath='{.status.readyReplicas}'="$WARM_POOL_SIZE" sandboxwarmpool/coding-agent --timeout=10m

    "$0" issue

    cat <<EOF

Local cluster ready. Two terminals:
  ./demo.sh dashboard          # browser on http://localhost:8000
  source demo/present.zsh      # PageDown = next command, Enter = run it
Limit: the runc sandbox cannot capture the flag here (see the header of local.sh).
Remove with: ./local.sh down
EOF
    ;;

  issue)
    step "Issue server (stand-in for the GitHub API, serves demo/issues/01-*.md)"
    TMP=$(mktemp -d)
    python3 - "$TMP" <<'EOF'
import glob, json, sys
f = sorted(glob.glob("demo/issues/*.md"))[0]
lines = open(f).read().split("\n")
json.dump({"title": lines[0].removeprefix("# "), "body": "\n".join(lines[2:]).strip()}, open(sys.argv[1] + "/issue.json", "w"))
open(sys.argv[1] + "/default.conf", "w").write(
    "server { listen 8080; location = /repos/demo/issues/1 { default_type application/json; alias /etc/nginx/conf.d/issue.json; } }\n")
EOF
    kubectl -n trusted create configmap issue-server --from-file="$TMP/issue.json" --from-file="$TMP/default.conf" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    kubectl apply -f local/issue-server.yaml
    kubectl -n trusted rollout restart deploy/issue-server >/dev/null
    kubectl -n trusted rollout status deploy/issue-server --timeout=3m
    rm -rf "$TMP"
    ;;

  down)
    kind delete cluster --name "$LOCAL_CLUSTER"
    docker rmi "$IMAGE" >/dev/null 2>&1 || true
    rm -f .kubeconfig
    ;;

  *) echo "Usage: ./local.sh up | issue | down"; exit 1 ;;
esac
