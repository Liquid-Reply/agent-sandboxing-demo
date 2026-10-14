# Source me: `source env.sh`
# Keep in sync with cluster.yaml (eksctl does no env substitution).

export KATA_VERSION="4.2.0"             # kata-deploy Helm chart
export AGENT_SANDBOX_VERSION="v1.0.3"   # kubernetes-sigs/agent-sandbox
export K8S_VERSION="1.36"               # check: aws eks describe-cluster-versions

export CLUSTER_NAME="kata-sandbox-demo"
export AWS_REGION="eu-central-1"
