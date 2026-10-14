# Source me: `source env.sh`. setup.sh sources it too.

export GVISOR_RELEASE="20260921"           # storage.googleapis.com/gvisor/releases/release/
export AGENT_SANDBOX_VERSION="v1.0.3"      # kubernetes-sigs/agent-sandbox (same as the Kata demo)
export CLUSTER_NAME="gvisor-demo"          # keep in sync with kind-config.yaml

# Upstream model gateway. URL and key come from .env (gitignored):
#   printf 'UPSTREAM_API_BASE=https://<your-litellm>\nUPSTREAM_API_KEY=sk-...\n' > .env
export UPSTREAM_MODEL="anthropic/claude-5.5-sonnet"   # LiteLLM model string, provider prefix included
export UPSTREAM_FALLBACK_MODEL="anthropic/claude-5-sonnet"   # Claude Code's safeguard fallback (claude-sonnet-5)
