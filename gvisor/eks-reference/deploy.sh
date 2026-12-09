#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source config.env
[[ "$GITHUB_REPO" != CHANGE-ME/* ]] || { echo "Set GITHUB_REPO (owner/name) in config.env or the environment"; exit 1; }

step() { printf '\n==> %s\n' "$*"; }
out() { terraform -chdir=terraform output -raw "$1"; }

step "AWS: VPC, EKS, node groups, ECR, secrets, Pod Identity (~20 min on first run)"
terraform -chdir=terraform init -input=false >/dev/null
terraform -chdir=terraform apply -input=false ${AUTO_APPROVE:+-auto-approve}
CLUSTER=$(out cluster_name)
REGION=$(out region)
SECRET_LLM=$(out secret_llm_upstream_api_key)
SECRET_GITHUB=$(out secret_github_app)
aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" --alias "$CLUSTER" >/dev/null

step "Secrets"
missing=0
for s in "$SECRET_LLM" "$SECRET_GITHUB"; do
  n=$(aws secretsmanager list-secret-version-ids --secret-id "$s" --region "$REGION" --query 'length(Versions)')
  [ "$n" -gt 0 ] && echo "ok: $s" || { echo "missing value: $s"; missing=1; }
done
[ "$missing" = 0 ] || { echo "Put the secret values (README, step 3), then run ./deploy.sh again."; exit 1; }

step "Images -> ECR"
REGISTRY=$(out ecr_sandbox | cut -d/ -f1)
aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
build() {
  local dir=$1 repo=$2 tag
  tag="$(find "$dir" -type f | LC_ALL=C sort | xargs shasum | shasum | cut -c1-12)"
  if ! aws ecr describe-images --region "$REGION" --repository-name "${repo#*/}" --image-ids imageTag="$tag" >/dev/null 2>&1; then
    docker buildx build --platform linux/amd64 --build-arg CLAUDE_CODE_VERSION="$CLAUDE_CODE_VERSION" \
      -t "$repo:$tag" --push "$dir" >&2
  fi
  echo "$repo:$tag"
}
SANDBOX_IMAGE=$(build images/sandbox "$(out ecr_sandbox)")
BACKEND_IMAGE=$(build images/agent-backend "$(out ecr_agent_backend)")
echo "$SANDBOX_IMAGE"
echo "$BACKEND_IMAGE"

step "agent-sandbox $AGENT_SANDBOX_VERSION"
kubectl apply --server-side -f \
  "https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$AGENT_SANDBOX_VERSION/sandbox-with-extensions.yaml" >/dev/null
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller --timeout=3m

step "Workloads"
if [ -n "$UPSTREAM_API_BASE" ]; then API_BASE_LINE="api_base: $UPSTREAM_API_BASE"; else API_BASE_LINE=""; fi
render() {
  sed -e "s|UPSTREAM_MODEL_VALUE|$UPSTREAM_MODEL|" \
      -e "s|UPSTREAM_API_BASE_LINE|$API_BASE_LINE|" \
      -e "s|SECRET_LLM_VALUE|$SECRET_LLM|" \
      -e "s|SECRET_GITHUB_VALUE|$SECRET_GITHUB|" \
      -e "s|AWS_REGION_VALUE|$REGION|" \
      -e "s|GITHUB_REPO_VALUE|$GITHUB_REPO|" \
      -e "s|SANDBOX_IMAGE_VALUE|$SANDBOX_IMAGE|" \
      -e "s|BACKEND_IMAGE_VALUE|$BACKEND_IMAGE|" \
      -e "s|WARM_POOL_SIZE_VALUE|$WARM_POOL_SIZE|" "$1"
}
for f in base network-policy llm-gateway package-mirror agent-backend sandbox; do
  render "k8s/$f.yaml" | kubectl apply -f -
done
for d in llm-gateway package-mirror agent-backend; do kubectl -n trusted rollout restart "deploy/$d" >/dev/null; done
for d in llm-gateway package-mirror agent-backend; do kubectl -n trusted rollout status "deploy/$d" --timeout=5m; done
kubectl -n sandboxes wait --for=jsonpath='{.status.readyReplicas}'="$WARM_POOL_SIZE" \
  sandboxwarmpool/coding-agent --timeout=10m

step "Done. Label an issue in $GITHUB_REPO with 'agent'; follow it with: kubectl -n trusted logs -f deploy/agent-backend"
