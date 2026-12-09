# Reference architecture: coding agents in gVisor sandboxes on EKS

A deployable starting point for running coding agents (here: Claude Code) on Amazon EKS, with every agent in its own [gVisor](https://gvisor.dev/) sandbox from a [kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) warm pool. Label a GitHub issue `agent` and a pull request comes back. Fork it, deploy it, extend it.

The stage demo with the runc-vs-gVisor escape game is in [`../eks`](../eks/README.md). This folder has no privileged pods, no planted flag and no demo dashboard.

## Architecture

```
                 ┌──────────────────────────── Amazon EKS ───────────────────────────────┐
                 │  system node group (namespace trusted)  │  sandbox node group (gVisor) │
 GitHub ◄──────► │  agent-backend   GitHub App key via     │  tainted, only sandboxes     │
 (issues, PRs)   │                  Pod Identity           │                              │
                 │      │ SandboxClaim, kubectl exec       │  warm pool                   │
                 │      └──────────────────────────────────┼─► [claimed][ready][ready]    │
 LLM provider ◄─ │  llm-gateway     LiteLLM + nginx, holds │        │                     │
                 │                  the key (Pod Identity) ◄────────┤ /v1/messages only   │
 pypi.org ◄───── │  package-mirror  proxpi                 ◄────────┘ pip                 │
                 │  agent-sandbox controller               │  deny-all egress otherwise   │
                 └─────────────────────────────────────────┴──────────────────────────────┘
```

| Piece | What it does | Where |
|---|---|---|
| VPC | 2 AZs, private nodes, one NAT gateway | `terraform/main.tf` |
| `system` node group | agent-sandbox controller, CoreDNS and everything in the `trusted` namespace | `terraform/main.tf` |
| `sandbox` node group | AL2023 with gVisor installed by user data, tainted `sandbox=true:NoSchedule`, RuntimeClass `gvisor`. Normal instances: gVisor's systrap platform needs no bare metal | `terraform/main.tf`, `k8s/base.yaml` |
| Warm pool `coding-agent` | Pre-started sandboxes (Claude Code, git, Python). A claim takes one in < 1 s, the pool refills | `k8s/sandbox.yaml` |
| `agent-backend` | Polls issues labelled `agent`, claims a sandbox, copies the repo in, runs `claude -p`, takes the commits out as a git bundle, pushes and opens the PR. Holds the GitHub App key (Secrets Manager, read via Pod Identity) | `images/agent-backend/`, `k8s/agent-backend.yaml` |
| `llm-gateway` | LiteLLM on localhost, nginx in front: allows only `/v1/messages` and `/v1/models` and adds the key. The provider key comes from Secrets Manager via Pod Identity | `k8s/llm-gateway.yaml` |
| `package-mirror` | [proxpi](https://github.com/EpicWink/proxpi), a caching PyPI proxy. The sandbox's only way to packages | `k8s/package-mirror.yaml` |

## What keeps the agent in

| Control | How |
|---|---|
| Own kernel | `runtimeClassName: gvisor`: the agent's syscalls go to gVisor's user-space kernel, not the node's |
| Only sandboxes on sandbox nodes | Taint + RuntimeClass scheduling |
| Deny-all egress | NetworkPolicy (VPC CNI network policy is on): DNS, `llm-gateway:4000` and `package-mirror:5000` only. No internet, no GitHub, no Kubernetes API, no ingress |
| No secrets | No GitHub token (the backend pushes), no model key (the gateway adds it), `automountServiceAccountToken: false`, `enableServiceLinks: false` |
| IMDS blocked | NetworkPolicy, plus hop limit 1 on the sandbox nodes (IMDSv2 tokens don't reach a pod) |
| Least privilege | Non-root (uid 1000), all capabilities dropped, no privilege escalation |
| Narrow GitHub access | GitHub App installed on one repo, tokens scoped to that repo, valid 1 h. Without the *Workflows* permission the agent can't change `.github/workflows` |
| Backend's cluster rights | Role in `sandboxes` only: claims, `get pods`, `pods/exec` |

## Setup

Needs AWS credentials, Terraform ≥ 1.10, kubectl, aws-cli, docker with buildx and a GitHub repo.

1. **GitHub App** (Settings → Developer settings → GitHub Apps → New). Webhook off. Repository permissions: *Contents*, *Issues*, *Pull requests*: read and write. Install it on **only** your repo. Note the App ID and generate a private key (`.pem`). Protect `main` (rules → require a pull request). Create the labels `agent` and `in-sandbox`.
2. **Config:** set `GITHUB_REPO` and the model in `config.env` (or export them). `UPSTREAM_MODEL` is any [LiteLLM model](https://docs.litellm.ai/docs/providers), `UPSTREAM_API_BASE` only for a non-default endpoint.
3. **First run** creates the AWS side (~20 min) and stops because the secrets are empty:
   ```bash
   ./deploy.sh
   ```
4. **Secrets** (put directly, so they never end up in the Terraform state):
   ```bash
   source config.env
   aws secretsmanager put-secret-value --region "$TF_VAR_region" \
     --secret-id "$TF_VAR_name/llm-upstream-api-key" --secret-string 'sk-...'
   aws secretsmanager put-secret-value --region "$TF_VAR_region" \
     --secret-id "$TF_VAR_name/github-app" \
     --secret-string "$(jq -n --arg id 123456 --rawfile key app.private-key.pem '{app_id: $id, private_key: $key}')"
   ```
5. **Second run** builds the images, installs agent-sandbox and the workloads, and waits for the pool:
   ```bash
   ./deploy.sh
   ```
6. **Try it:** label an issue `agent`, then `kubectl -n trusted logs -f deploy/agent-backend` (after `source config.env`).

## Extending it

| You want | Change |
|---|---|
| Another model or provider | `UPSTREAM_MODEL`, and the `model_list` in `k8s/llm-gateway.yaml`. For Amazon Bedrock, give the `llm-gateway` role Bedrock access instead of storing a key |
| Budgets and limits per sandbox | LiteLLM virtual keys (needs Postgres). The sandbox then holds a limited key instead of none |
| npm, Go modules, … | A second proxy in `trusted` (for example Verdaccio), an egress rule in `k8s/network-policy.yaml` and its env var in `k8s/sandbox.yaml` |
| Tools in the sandbox | `images/sandbox/Dockerfile` |
| Webhooks instead of polling | An Ingress to the backend and a webhook secret on the GitHub App |
| Interactive access (VS Code, shells) | The agent-sandbox `sandbox-router`; see the [kind demo](../kind/README.md) |
| More or bigger sandbox nodes | `sandbox_instance_type`, `sandbox_nodes_max` (`terraform/variables.tf`); `WARM_POOL_SIZE` |
| Production Terraform | A remote state backend, `endpoint_public_access_cidrs` limited to your network, one NAT gateway per AZ |

## Teardown

```bash
source config.env
terraform -chdir=terraform destroy
```

ECR repositories and secrets are deleted with it (no recovery window).

## Versions

| Component | Version |
|---|---|
| EKS / AL2023 | 1.36 |
| gVisor | release-20260921 |
| agent-sandbox | v1.0.11 |
| Claude Code | 2.1.304 |
| LiteLLM | v1.102.1 |
| proxpi | 1.3.1 |
| terraform-aws-modules: eks / vpc | ~> 21.30 / ~> 6.8 |
