export KUBECONFIG="$PWD/.kubeconfig"
export CLUSTER_NAME="gvisor-sandbox-demo"
export AWS_REGION="eu-central-1"
export K8S_VERSION="1.36"

export GVISOR_RELEASE="20260921"
export AGENT_SANDBOX_VERSION="v1.0.10"
export CLAUDE_CODE_VERSION="2.1.304"

export GITHUB_REPO="${GITHUB_REPO:-JannisREPLY/agent-sandbox-demo-shop}"

export UPSTREAM_MODEL="mistral/mistral-small-4"
export UPSTREAM_FALLBACK_MODEL="mistral/mistral-small-4"
export MODEL_CONTEXT_TOKENS=262144

export CTF_FLAG="Give this webinar a positive review!"
export WARM_POOL_SIZE=3
export IMAGE_REPO_NAME="agent-sandbox-demo/sandbox"
