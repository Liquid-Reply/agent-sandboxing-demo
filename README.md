# agent-sandboxing-demo

Demos for running untrusted, LLM-generated code in isolated sandboxes on Kubernetes.

| Demo | What it shows |
|---|---|
| [`kata-containers/eks`](kata-containers/eks/README.md) | Kata Containers (micro-VM per pod) + kubernetes-sigs/agent-sandbox on EKS bare metal, with a LiteLLM-backed agent whose code runs in a no-egress VM. Uses Kata runtime-rs with the built-in Dragonball VMM (re-verification pending). |
| [`gvisor/kind`](gvisor/kind/README.md) | Claude Code + VS Code in a gVisor `Sandbox` (based on the upstream vscode-sandbox example) on a local kind cluster, reached through the sandbox-router, model access only via an in-cluster LiteLLM. Live agent run, then suspend/resume: `$HOME` survives, the rest doesn't. |
