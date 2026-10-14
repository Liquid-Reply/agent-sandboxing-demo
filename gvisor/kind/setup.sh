#!/usr/bin/env bash
# Builds the whole demo on a local kind cluster and ends with ./demo.sh check.
# Safe to re-run. Tear down with: kind delete cluster --name gvisor-demo
set -euo pipefail
cd "$(dirname "$0")"
source env.sh
if [ -f .env ]; then set -a; source .env; set +a; fi
: "${UPSTREAM_API_KEY:?put UPSTREAM_API_KEY=sk-... into $(pwd)/.env}"
: "${UPSTREAM_API_BASE:?put UPSTREAM_API_BASE=https://... into $(pwd)/.env}"

step() { printf '\n==> %s\n' "$*"; }

step "gVisor $GVISOR_RELEASE"
ARCH=$(docker info --format '{{.Architecture}}')        # aarch64 | x86_64
BIN=".bin/$GVISOR_RELEASE-$ARCH"
if [ ! -x "$BIN/runsc" ]; then
  mkdir -p "$BIN"
  url="https://storage.googleapis.com/gvisor/releases/release/$GVISOR_RELEASE/$ARCH/gvisor.tar.bz2"
  curl -fsSL -o "$BIN/gvisor.tar.bz2" "$url"
  curl -fsSL -o "$BIN/gvisor.tar.bz2.sha512" "$url.sha512"
  (cd "$BIN" && shasum -a 512 -c gvisor.tar.bz2.sha512 && tar xjf gvisor.tar.bz2 && rm gvisor.tar.bz2*)
fi

step "kind cluster $CLUSTER_NAME"
kind get clusters | grep -qx "$CLUSTER_NAME" || kind create cluster --config kind-config.yaml
kubectl config use-context "kind-$CLUSTER_NAME" >/dev/null
NODE="$CLUSTER_NAME-control-plane"
# runsc needs gvisor-bin/ next to itself (sentry sidecar)
docker cp "$BIN/runsc" "$NODE:/usr/local/bin/runsc"
docker cp "$BIN/containerd-shim-runsc-v1" "$NODE:/usr/local/bin/containerd-shim-runsc-v1"
docker cp "$BIN/gvisor-bin" "$NODE:/usr/local/bin/"
docker cp runsc.toml "$NODE:/etc/containerd/runsc.toml"
kubectl apply -f manifests/runtimeclass.yaml

step "agent-sandbox $AGENT_SANDBOX_VERSION + router"
kubectl apply --server-side -f \
  "https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$AGENT_SANDBOX_VERSION/sandbox-with-extensions.yaml" >/dev/null
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller --timeout=3m
kubectl apply -k router/ >/dev/null
kubectl -n agent-sandbox-system rollout status deploy/sandbox-router --timeout=3m

step "sandbox image"
docker build -q -t claude-sandbox:dev image
kind load docker-image claude-sandbox:dev --name "$CLUSTER_NAME"

step "LiteLLM"
kubectl create namespace litellm --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# Keep the local key stable across re-runs.
MASTER_KEY=$(kubectl -n litellm get secret litellm-keys -o jsonpath='{.data.LITELLM_MASTER_KEY}' 2>/dev/null | base64 -d || true)
MASTER_KEY=${MASTER_KEY:-sk-local-$(openssl rand -hex 16)}
kubectl -n litellm create secret generic litellm-keys --dry-run=client -o yaml \
  --from-literal=UPSTREAM_API_BASE="$UPSTREAM_API_BASE" \
  --from-literal=UPSTREAM_API_KEY="$UPSTREAM_API_KEY" \
  --from-literal=LITELLM_MASTER_KEY="$MASTER_KEY" | kubectl apply -f -
kubectl create secret generic sandbox-model-key --dry-run=client -o yaml \
  --from-literal=key="$MASTER_KEY" | kubectl apply -f -
sed -e "s|UPSTREAM_FALLBACK_MODEL|$UPSTREAM_FALLBACK_MODEL|" -e "s|UPSTREAM_MODEL|$UPSTREAM_MODEL|" manifests/litellm.yaml | kubectl apply -f -
kubectl -n litellm rollout restart deploy/litellm   # pick up config/secret changes
kubectl -n litellm rollout status deploy/litellm --timeout=5m

step "Sandbox"
kubectl apply -f manifests/sandbox.yaml
kubectl wait --for=condition=Ready sandbox/sandbox-example --timeout=5m

step "Preflight"
./demo.sh check
