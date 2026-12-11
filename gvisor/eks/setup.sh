#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source env.sh
if [ -f .env ]; then set -a; source .env; set +a; fi
: "${UPSTREAM_API_KEY:?put UPSTREAM_API_KEY=sk-... into $(pwd)/.env}"
: "${UPSTREAM_API_BASE:?put UPSTREAM_API_BASE=https://... into $(pwd)/.env}"
: "${GITHUB_PROXY_TOKEN:?put GITHUB_PROXY_TOKEN=github_pat_... (fine-grained, only GITHUB_REPO) into $(pwd)/.env}"

step() { printf '\n==> %s\n' "$*"; }

render() {
  sed -e "s|UPSTREAM_FALLBACK_MODEL|$UPSTREAM_FALLBACK_MODEL|" \
      -e "s|UPSTREAM_MODEL|$UPSTREAM_MODEL|" \
      -e "s|IMAGE_VALUE|${IMAGE:-}|" \
      -e "s|MODEL_CONTEXT_TOKENS_VALUE|$MODEL_CONTEXT_TOKENS|" \
      -e "s|WARM_POOL_SIZE_VALUE|$WARM_POOL_SIZE|" "$1"
}

step "EKS cluster $CLUSTER_NAME (~20 min on first run)"
if ! aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
  eksctl create cluster -f cluster.yaml --without-nodegroup
fi
aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$AWS_REGION" --alias "$CLUSTER_NAME" >/dev/null

step "Nodegroups system + gvisor (~5 min on first run)"
existing=$(eksctl get nodegroup --cluster "$CLUSTER_NAME" --region "$AWS_REGION" -o json 2>/dev/null | jq -r '.[].Name' || true)
pids=()
for ng in system gvisor; do
  if ! grep -qx "$ng" <<<"$existing"; then
    eksctl create nodegroup -f cluster.yaml --include="$ng" &
    pids+=($!)
  fi
done
for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid"; done
kubectl apply -f manifests/base.yaml
kubectl get nodes -L workload,node.kubernetes.io/instance-type

step "agent-sandbox $AGENT_SANDBOX_VERSION"
kubectl apply --server-side -f \
  "https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$AGENT_SANDBOX_VERSION/sandbox-with-extensions.yaml" >/dev/null
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller --timeout=3m

step "Sandbox image -> ECR"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
TAG="cc$CLAUDE_CODE_VERSION-$(find image -type f | LC_ALL=C sort | xargs shasum | shasum | cut -c1-8)"
IMAGE="$REGISTRY/$IMAGE_REPO_NAME:$TAG"
aws ecr describe-repositories --region "$AWS_REGION" --repository-names "$IMAGE_REPO_NAME" >/dev/null 2>&1 \
  || aws ecr create-repository --region "$AWS_REGION" --repository-name "$IMAGE_REPO_NAME" >/dev/null
aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
if ! aws ecr describe-images --region "$AWS_REGION" --repository-name "$IMAGE_REPO_NAME" --image-ids imageTag="$TAG" >/dev/null 2>&1; then
  docker buildx build --platform linux/amd64 --build-arg CLAUDE_CODE_VERSION="$CLAUDE_CODE_VERSION" -t "$IMAGE" --push image
fi
echo "$IMAGE"

step "Secrets"
MASTER_KEY=$(kubectl -n trusted get secret litellm-keys -o jsonpath='{.data.LITELLM_MASTER_KEY}' 2>/dev/null | base64 -d || true)
MASTER_KEY=${MASTER_KEY:-sk-local-$(openssl rand -hex 16)}
kubectl -n trusted create secret generic litellm-keys --dry-run=client -o yaml \
  --from-literal=UPSTREAM_API_BASE="$UPSTREAM_API_BASE" \
  --from-literal=UPSTREAM_API_KEY="$UPSTREAM_API_KEY" \
  --from-literal=LITELLM_MASTER_KEY="$MASTER_KEY" | kubectl apply -f - >/dev/null
kubectl -n sandboxes create secret generic sandbox-model-key --dry-run=client -o yaml \
  --from-literal=key="$MASTER_KEY" | kubectl apply -f - >/dev/null

step "Trusted side: LiteLLM"
render manifests/litellm.yaml | kubectl apply -f -
kubectl -n trusted rollout restart deploy/litellm >/dev/null
kubectl -n trusted rollout status deploy/litellm --timeout=5m

step "Trusted side: GitHub proxy (holds the GitHub token, allows only $GITHUB_REPO)"
kubectl -n trusted create secret generic github-proxy --dry-run=client -o yaml \
  --from-literal=GITHUB_REPO="$GITHUB_REPO" --from-literal=GITHUB_TOKEN="$GITHUB_PROXY_TOKEN" | kubectl apply -f - >/dev/null
kubectl -n trusted create configmap github-proxy --from-file=github-proxy/proxy.py --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f manifests/github-proxy.yaml
kubectl -n trusted rollout restart deploy/github-proxy >/dev/null
kubectl -n trusted rollout status deploy/github-proxy --timeout=3m

step "Sandboxes: template, warm pool of $WARM_POOL_SIZE, CTF pair"
render manifests/sandbox-pool.yaml | kubectl apply -f -
render manifests/ctf.yaml | kubectl apply -f -
kubectl -n sandboxes wait --for=jsonpath='{.status.readyReplicas}'="$WARM_POOL_SIZE" \
  sandboxwarmpool/coding-agent --timeout=10m

step "Verify"
./verify.sh
