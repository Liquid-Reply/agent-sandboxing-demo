# agent-sandboxing-demo

Demos for running untrusted, LLM-generated code in isolated sandboxes on Kubernetes.

| Demo | What it shows |
|---|---|
| [`kata-containers/eks`](kata-containers/eks/README.md) | Kata Containers (micro-VM per pod) + kubernetes-sigs/agent-sandbox on EKS bare metal, with a LiteLLM-backed agent whose code runs in a no-egress VM. Uses Kata runtime-rs with the built-in Dragonball VMM (re-verification pending). |
| [`gvisor/eks`](gvisor/eks/README.md) | Give an agent a computer with plain `kubectl`: Claude Code in gVisor sandboxes from an agent-sandbox warm pool on EKS (normal instances, no bare metal), a watch-only dashboard on a second screen. Finale: a capture-the-flag side-by-side started by a poisoned GitHub issue — the same privileged escape captures the flag on the host kernel (runc) and is held by gVisor. |
| [`gvisor/eks-reference`](gvisor/eks-reference/README.md) | Reference architecture to fork and deploy (Terraform): Claude Code in gVisor sandboxes from a warm pool, in-cluster agent backend with a GitHub App via Pod Identity, LiteLLM gateway that adds the model key, PyPI mirror as the only egress, IMDS blocked. No demo parts. |
| [`gvisor/kind`](gvisor/kind/README.md) | Claude Code + VS Code in a gVisor `Sandbox` (based on the upstream vscode-sandbox example) on a local kind cluster, reached through the sandbox-router, model access only via an in-cluster LiteLLM. Live agent run, then suspend/resume: `$HOME` survives, the rest doesn't. |
