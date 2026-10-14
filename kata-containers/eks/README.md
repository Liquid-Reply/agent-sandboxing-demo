# Kata Containers + Agent Sandbox on EKS

A hands-on demo of running **LLM-generated code in hardware-isolated sandboxes** on Amazon EKS, using [Kata Containers](https://katacontainers.io/) and [kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox). An agent backed by LiteLLM writes Python, and that code runs inside a micro-VM that has no network egress and no credentials.

## The problem

Coding agents write and execute code nobody has reviewed. In a normal container that code shares the host kernel with every other pod on the node, so a kernel exploit or container escape reaches the node and everything on it. The code also inherits whatever the pod can reach: the internet, cluster services, the EC2 metadata endpoint, mounted tokens.

For untrusted, model-generated code you want three things:

1. **A strong isolation boundary**, i.e. a VM rather than just namespaces and cgroups.
2. **No way out**: no egress, no credentials, no Kubernetes API token.
3. **A clean split between planning and execution**, so the component holding the secrets (the agent and its model API key) never runs the untrusted code.

## The idea

| Layer | What provides it | What it buys you |
|---|---|---|
| VM isolation | **Kata Containers** (`kata-dragonball` RuntimeClass, runtime-rs with built-in VMM) | Every sandbox pod runs its own guest kernel inside a lightweight VM. A kernel exploit lands in the guest, not on the node. |
| Sandbox lifecycle | **agent-sandbox** `Sandbox` CRD + controller | A stateful, singleton, addressable pod per agent session, the Kubernetes-native primitive for "an agent's computer". Warm pools and claims are available for production. |
| Access path | **agent-sandbox router** | One stable endpoint that routes by `X-Sandbox-ID` / `X-Sandbox-Namespace` / `X-Sandbox-Port` headers. Direct pod port-forwarding doesn't work with Kata, and the router is also where authz sits later. |
| No way out | **NetworkPolicy** (VPC CNI network policy) + pod hardening | Deny-all egress, ingress only from the router, no ServiceAccount token, non-root, read-only root filesystem. |
| Brains | **LiteLLM** (any OpenAI-compatible gateway) | OpenAI-compatible gateway to the model. Only the agent talks to it; the API key never enters the cluster. |

The agent (`agent/agent.py`) is an interactive chat session built on standard OpenAI-style tool calling, the same shape as hosted code interpreters and sandbox services like E2B or Daytona:

1. You type a task. The model gets four tools: `run_python`, `run_shell`, `write_file` and `read_file`.
2. Each tool call is POSTed to the router with the `X-Sandbox-*` headers.
3. The router forwards it to `executor.py` inside the Kata VM, which runs it and returns stdout, stderr and exit_code.
4. The result goes back to the model, and this repeats until it answers. Then you type the next task.

The session is **stateful**. The conversation continues, and Python variables and imports persist between `run_python` calls, like a Jupyter kernel. The state lives in a worker process inside the VM, so code that crashes or exits the interpreter only resets that state. Slash commands let you drive the sandbox yourself:

| Command | What it does |
|---|---|
| `/scenario [name]` | List or run a canned demo: `proof`, `breakout`, `stateful` (see below) |
| `/upload <local> [remote]` | Copy a laptop file into the sandbox (`/tmp`), and tell the model about it |
| `/download <remote> [local]` | Copy a file the agent produced back to the laptop |
| `/approve [on\|off]` | Human-in-the-loop: confirm every tool call before it runs |
| `/reset` | New conversation and fresh Python state (files in `/tmp` stay) |

The scenarios are chosen so the output **proves** something:

- **`proof`**: the original task. It proves execution, VM isolation and no egress (details below).
- **`breakout`**: the model plays red-teamer. It looks for credentials, the ServiceAccount token, IMDS, the Kubernetes API and the internet, tries to write outside `/tmp`, and checks for a hypervisor. It ends with a table of what failed and why.
- **`stateful`**: two prompts. The first builds a dataset in a variable, and the second analyses that same variable without recomputing it. Afterwards, `/download report.md` pulls the result to the laptop.

The `proof` task is built so that its output proves each property:

- **It really executes:** the model has to compute a SHA-256 over the first 1000 primes, which it can't guess.
- **It's a VM:** the reported kernel release is the Kata guest kernel, not the AL2023 host kernel.
- **No egress:** the model is asked to fetch `https://example.com` from the sandbox. The request fails, and the agent still finishes.

## Why these infrastructure choices

- **Bare metal (`c5.metal`).** Kata needs `/dev/kvm`. EKS managed nodegroups can't turn on nested virtualization yet, so bare metal is the simplest reliable option. It is expensive (about $4+/h), so it's created last and deleted first. Nested virtualization via Karpenter on C8i/M8i/R8i is the production route.
- **A small untainted `system` nodegroup.** The metal node is tainted `sandbox=true:NoSchedule`, so CoreDNS, the agent-sandbox controller and the router need somewhere else to run.
- **AL2023, not Bottlerocket.** kata-deploy writes binaries and containerd config to the host, which Bottlerocket's read-only root filesystem doesn't allow.
- **VPC CNI network policy enabled in `cluster.yaml`.** It's off by default on EKS, and without it the NetworkPolicy is silently ignored.
- **Executor mounted from a ConfigMap into `python:3.14-slim`.** No image to build or push. The executor stays deliberately simple (stdlib, no auth, runs whatever it gets); the security comes from Kata plus the NetworkPolicy, not from the executor's code. The flip side is stdlib-only: there's no egress, so `pip install` can't work inside the sandbox. Tasks that need pandas and similar libraries require a custom image.
- **Agent on the laptop.** This makes the trusted/untrusted split visible in a demo. In production the agent would run as its own workload, reaching the router through a Gateway with router authz enabled.

## Layout

```
eks/
├── README.md                 this file
├── env.sh                    pinned versions, cluster name, region
├── cluster.yaml              eksctl: vpc-cni addon w/ network policy, system + kata-metal nodegroups
├── kata-values.yaml          kata-deploy Helm values (DaemonSet on metal only, dragonball shim)
├── manifests/
│   └── kata-smoke.yaml       plain pod to verify Kata (guest vs host kernel)
├── router/
│   └── kustomization.yaml    upstream router manifests, image tag pinned
├── sandbox/
│   ├── kustomization.yaml    kubectl apply -k sandbox/
│   ├── executor.py           stdlib execute/shell/files API (stateful Python) inside the VM
│   ├── sandbox.yaml          Sandbox CR: kata-dragonball, hardened pod
│   └── networkpolicy.yaml    deny-all egress, ingress only from the router
├── agent/
│   └── agent.py              interactive LiteLLM agent session (run with `uv run`)
├── verify-sandbox.sh         proves isolation, egress/ingress lockdown, router path (all lines OK)
└── verify-cleanup.sh         checks that nothing billable is left
```

## Versions

| Component | Version |
|---|---|
| EKS | 1.36 |
| kata-deploy Helm chart | 4.2.0 |
| agent-sandbox (controller, extensions, router) | v1.0.3 |
| VPC CNI addon | latest for 1.36 |
| Kata guest kernel / AL2023 host kernel (observed) | 6.18.35 / 6.18.48-107.148.amzn2023 |
| Tooling tested | eksctl 0.230, kubectl 1.37, helm 4.3, aws-cli 2.37, uv 0.8, jq 1.8 |
| LiteLLM model tested | `gpt-6-luna` |

## Quick start

> **Cost warning:** the `c5.metal` node bills from the moment it's created (about $4+/h). Always run cleanup (last block below).

Prerequisites: AWS credentials for the target account, the tools from the Versions table, a LiteLLM API key, and at least 98 on-demand standard vCPUs of quota in the region.

```bash
cd kata-containers/eks
source env.sh

# 1. Cluster (~20 min). Afterwards kubectl points at the new cluster; check it.
eksctl create cluster -f cluster.yaml --without-nodegroup
kubectl config current-context

# 2. Nodegroups in parallel (~5 min). $$$ starts here.
eksctl create nodegroup -f cluster.yaml --include=system &
eksctl create nodegroup -f cluster.yaml --include=kata-metal &
wait

# 3. Kata (~2 min). No --wait: a crashloop would just hang it.
helm install kata-deploy oci://ghcr.io/kata-containers/kata-deploy-charts/kata-deploy \
  --version "$KATA_VERSION" -n kube-system -f kata-values.yaml
kubectl -n kube-system rollout status ds/kata-deploy --timeout=5m
sleep 60   # kata-deploy just restarted containerd on the metal node

# 4. Smoke test: guest kernel must differ from host kernel
kubectl apply -f manifests/kata-smoke.yaml
kubectl wait --for=condition=Ready pod/kata-smoke --timeout=180s
kubectl exec kata-smoke -- uname -r

# 5. agent-sandbox controller + router + the sandbox
kubectl apply --server-side -f \
  "https://github.com/kubernetes-sigs/agent-sandbox/releases/download/${AGENT_SANDBOX_VERSION}/sandbox-with-extensions.yaml"
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller --timeout=3m
kubectl apply -k router/
kubectl -n agent-sandbox-system rollout status deploy/sandbox-router --timeout=3m
kubectl apply -k sandbox/
kubectl wait --for=condition=Ready sandbox/kata-demo --timeout=180s

# 6. Verify, then run the agent
kubectl -n agent-sandbox-system port-forward svc/sandbox-router-svc 8080:8080 &
./verify-sandbox.sh            # all five lines must say OK
export LITELLM_BASE_URL="https://<your-litellm>/v1"
export LITELLM_API_KEY="sk-..."
curl -s -H "Authorization: Bearer $LITELLM_API_KEY" \
  "${LITELLM_BASE_URL%/v1}/v1/models" | jq -r '.data[].id'
export LITELLM_MODEL="gpt-6-luna"   # or any tool-calling model from the list
uv run agent/agent.py proof   # scripted check, exits when done
# expected sha256: 1b2a2bb15bc74f8503c255f50885cf72e8feb6cf05208714cc6ccc2adafbdc76
uv run agent/agent.py         # interactive session: /help, /scenario breakout, ...

# 7. Cleanup (mandatory)
pkill -f "port-forward svc/sandbox-router-svc"
eksctl delete cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" --wait
./verify-cleanup.sh
```

Pause between sessions instead of rebuilding: `eksctl scale nodegroup --cluster "$CLUSTER_NAME" --name kata-metal --nodes 0 --nodes-min 0`.

Two issues hit on the first run:

- **kata-deploy crashloops** with `DEFAULT_SHIM 'qemu-runtime-rs' must be one of the configured SHIMS`: fixed in `kata-values.yaml` (`defaultShim.amd64: dragonball`). Only a problem if you change the shim selection.
- **A Kata pod restarts every ~90 s** (exit 137, `SandboxChanged`): seen once on a pod created right after kata-deploy. Delete and recreate the pod.

## What this demo deliberately doesn't do

- **Router authz** is left at the upstream default `allow-all`. Use `--authz-mode=tokenreview` or `scoped-token` for anything real. This matters more now that the executor also exposes shell and file endpoints: anyone who can reach the router can use them.
- **One shared sandbox.** Every agent session talks to the same `kata-demo` pod, so files in `/tmp` survive `/reset` and are shared across sessions. The production pattern is one sandbox per session, claimed from a warm pool (see below).
- **No egress allowlist.** Deny-all is the right default, but real agents often need a package mirror or internal APIs. That calls for FQDN-aware egress, such as an egress proxy or Admin `ClusterNetworkPolicy` tiers.
- **No warm pools.** VM boot adds cold-start latency; `SandboxWarmPool` plus `SandboxClaim` hides it.
- **No VMM benchmark.** The demo uses Dragonball (the Kata-recommended built-in VMM, 130Mi overhead vs 320Mi for QEMU) but doesn't measure cold start or density.
