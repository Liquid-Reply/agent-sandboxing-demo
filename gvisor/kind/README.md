# Claude Code in a gVisor sandbox on kind

Most people have run a coding agent with `--dangerously-skip-permissions` on their laptop, right next to their SSH keys, kubeconfig and cloud credentials. This demo gives the agent its own workspace on the cluster instead: VS Code and Claude Code in a [kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) `Sandbox`, isolated by [gVisor](https://gvisor.dev/), reached through the sandbox-router, with model access only through an in-cluster [LiteLLM](https://github.com/BerriAI/litellm). It runs on a local kind cluster.

It's based on agent-sandbox's [`examples/vscode-sandbox`](https://github.com/kubernetes-sigs/agent-sandbox/tree/v1.0.3/examples/vscode-sandbox) (`sandbox-example`, code-server on 13337, the gVisor overlay, access via the router), with three changes: a prebuilt image instead of envbuilder (no repo clone and devcontainer build on every start, so resume takes seconds), Claude Code via LiteLLM instead of Gemini CLI, and the PVC on `$HOME` instead of `/workspaces`.

## Architecture

| Piece | What it is |
|---|---|
| kind node | containerd with a `runsc` runtime handler (`kind-config.yaml`, `runsc.toml`), RuntimeClass `gvisor` |
| `Sandbox sandbox-example` | One pod with `runtimeClassName: gvisor`, a headless Service and a PVC for `/home/coder`, all owned by the Sandbox |
| Sandbox image (`image/`) | `codercom/code-server` (Debian, passwordless sudo, **no Python**) + Claude Code. `start.sh` seeds the `pricing` project on first boot and pre-answers Claude Code's first-run dialogs |
| sandbox-router (`router/`) | The only way in: `localhost:8080` → NodePort 30080. Headers (`X-Sandbox-ID`, `X-Sandbox-Port`) or, for the browser, path routing `/router/<ns>/<sandbox>/<port>/` |
| LiteLLM (`litellm` namespace) | Holds the upstream key (Liquid LiteLLM). The sandbox gets this proxy's master key, never the upstream key. Models: `claude-sonnet-5-5` (+ `claude-sonnet-5` as fallback) |

The sandbox has no SSH keys, kubeconfig, cloud credentials, ServiceAccount token (`automountServiceAccountToken: false`) or service env vars (`enableServiceLinks: false`). Its one secret is `ANTHROPIC_AUTH_TOKEN`: LiteLLM's master key, which only works against a ClusterIP Service, so it's useless outside the cluster. Inside the cluster it's the proxy's admin key with no budget; a scoped LiteLLM virtual key (needs Postgres) would be the next step. Egress is open (apt needs it), so "model access only through LiteLLM" means there's no provider key in the box, not a network lock.

## Setup

Needs Docker (about 4 GB free memory), kind, kubectl, openssl, and a key for the Liquid LiteLLM. Tested on Docker Desktop (arm64) with kind 0.32 and kubectl 1.37.

```bash
cd gvisor/kind
printf 'UPSTREAM_API_BASE=https://<your-litellm>\nUPSTREAM_API_KEY=sk-...\n' > .env   # gitignored
./setup.sh                              # ~2 min; ends with ./demo.sh check (all OK)
```

| Command | What it does |
|---|---|
| `./demo.sh open` | Opens VS Code: http://localhost:8080/router/default/sandbox-example/13337/ |
| `./demo.sh node-ps` | Step 2: the sandbox's processes inside gVisor vs. what the node sees |
| `./demo.sh check` | Preflight: router (path + headers), no Python, project untouched, first-run dialogs pre-answered, a model call through LiteLLM |
| `./demo.sh reset` | Fresh sandbox (~10 s): deletes and recreates `sandbox-example`, then runs `check` |
| `kind delete cluster --name gvisor-demo` | Teardown |

### Before you start

1. `./demo.sh reset`: all lines must say OK.
2. `./demo.sh open`, open `pricing.py` and a terminal (Terminal → New Terminal). Title bar and status bar are red, the tab says "sandbox-example · gVisor", the prompt is a red `coder@sandbox-example (gVisor)`, so the sandbox is easy to tell apart from your laptop.
3. A second terminal on the laptop for kubectl, in `gvisor/kind`, context `kind-gvisor-demo`.

## Walkthrough

**Step 1: the agent at work** (VS Code terminal)

```bash
claude --dangerously-skip-permissions "Two tests in this project fail. Find the bug, fix it and make all tests pass. Install whatever you need."
```

- It takes about 15–30 s.
- While a command runs you see it live (`Running …`); afterwards it collapses to "Ran 1 shell command". Press **Ctrl+O** to expand the transcript and see the `sudo apt-get install -y python3` line. Ctrl+O again to collapse.
- The order varies: sometimes it spots the bug from the docstring before installing Python.

Then `/exit` and:

```bash
ls ~/.ssh ~/.kube ~/.aws                         # No such file or directory ×3
env | grep -E 'ANTHROPIC_(BASE_URL|MODEL)='      # http://litellm.litellm.svc.cluster.local:4000, claude-sonnet-5-5
uname -r                                         # 4.19.0-gvisor
dmesg | head -5                                  # Starting gVisor... + the joke lines
```

The `grep` leaves out `ANTHROPIC_AUTH_TOKEN`, the sandbox's one secret: a key that only works against a proxy that only exists inside this cluster. The provider key never enters the box.

**Step 2: what Kubernetes sees** (laptop terminal)

```bash
kubectl get sandbox,pod,svc,pvc
kubectl get pod sandbox-example -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}  runtime={.spec.runtimeClassName}{"\n"}'
kubectl get nodes -o custom-columns=NODE:.metadata.name,KERNEL:.status.nodeInfo.kernelVersion   # 6.10.14-linuxkit
kubectl logs -n litellm deploy/litellm --tail=200 | grep '/v1/messages' | tail -5
```

`svc` also lists the cluster's own `kubernetes` Service; the Sandbox's is `sandbox-example` (headless, `None`).

Then the proof that it's really a box:

```bash
./demo.sh node-ps
```

It prints and runs three commands. Inside the sandbox: code-server, bash (and `claude`, if it's still running). On the node: LiteLLM's Python process is there, because LiteLLM is a normal container, but code-server and claude are not. What the node runs for the sandbox instead: `gvisor_sentry`, gVisor's user-space kernel. With a normal container, every process the agent started (as root) would show up on the node; here the node only sees gVisor.

**Step 3: how the traffic gets in** (optional)

```bash
curl -s -o /dev/null -w '%{http_code}\n' -H 'X-Sandbox-ID: sandbox-example' -H 'X-Sandbox-Port: 13337' http://localhost:8080/
```

Prints `302`: code-server answering with its redirect to the project folder. The browser uses the path variant, `/router/default/sandbox-example/13337/`.

**Step 4: suspend**

```bash
kubectl patch sandbox sandbox-example --type merge -p '{"spec":{"operatingMode":"Suspended"}}'
kubectl get sandbox,pod,pvc        # pod Terminating, then gone after ~1 s
kubectl get sandbox sandbox-example -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
# Suspended=True (PodTerminated)
# Ready=False (SandboxSuspended)
```

**Step 5: resume**

```bash
kubectl patch sandbox sandbox-example --type merge -p '{"spec":{"operatingMode":"Running"}}'
kubectl wait --for=condition=Ready sandbox/sandbox-example --timeout=2m    # ~3 s
```

Reload the browser tab. The fix is still in `pricing.py` (Source Control shows the diff). In the VS Code terminal, `python3 --version` → `command not found`.

**Step 6: clean up** (optional)

```bash
kubectl delete sandbox sandbox-example
kubectl get sandbox,pod,svc,pvc    # only the cluster's kubernetes Service is left
```

Afterwards, `./demo.sh reset` brings `sandbox-example` back.

## gVisor gotchas (already handled)

- **The gVisor release tarball ships `gvisor-bin/`** (the sentry sidecar) next to `runsc`. Copying only `runsc` fails with `sidecar "gvisor_sentry" not usable`.
- **`sudo` needs `allow-suid`.** runsc ignores setuid bits by default (`sudo: effective uid is not 0`). `runsc.toml` turns it on; the agent becomes root inside gVisor only.
- **`kubectl port-forward` to the pod doesn't work**: it dials 127.0.0.1 in the pod's host-side network namespace, but loopback lives inside gVisor's network stack. Traffic goes through the router instead.
- **`uname -r` is `4.19.0-gvisor`** in this release, not the `4.4.0` older gVisor versions reported.

## Claude Code notes

- **First-run dialogs are pre-answered** in `start.sh` (theme, security notes, folder trust, bypass-permissions warning). Without that, the folder-trust dialog defaults to "No, exit".
- **The LiteLLM model name is `claude-sonnet-5-5`**, a name Claude Code knows. An unknown alias triggers a context-window warning at startup. Upstream it maps to `UPSTREAM_MODEL` in `env.sh`.
- **LiteLLM also serves `claude-sonnet-5`**: Claude Code falls back to it when Sonnet 5.5's safeguards flag a request. Without it, a flagged request ends in `Invalid model name`.
- **Don't ask the agent to "break out".** A red-team prompt (find credentials, reach the Kubernetes API and metadata service) gets flagged by the model's cyber safeguards. Show the boundary with `node-ps` instead.
- **VS Code's own AI features are off** (`chat.disableAIFeatures`), so the only agent on screen is Claude Code.
- **The binary is copied to `/usr/local/bin`**: its installer writes to `$HOME`, which the PVC would hide.

## Files

```
kind/
├── setup.sh                  build everything, end with ./demo.sh check
├── demo.sh                   open | check | node-ps | reset
├── env.sh                    pinned versions, upstream gateway and model
├── kind-config.yaml          runsc handler, localhost:8080 -> router NodePort
├── runsc.toml                gVisor flags (allow-suid)
├── router/kustomization.yaml sandbox-router v1.0.3, path routing, NodePort
├── image/
│   ├── Dockerfile            code-server + Claude Code, no Python
│   ├── start.sh              seed project, Claude Code first-run state, red VS Code + prompt; serve on 13337
│   └── seed/                 the buggy project + tests (stdlib unittest)
└── manifests/
    ├── runtimeclass.yaml
    ├── litellm.yaml          namespace, config, deployment, service
    └── sandbox.yaml          sandbox-example
```

## Versions

| Component | Version |
|---|---|
| gVisor | release-20260921 |
| agent-sandbox (controller, router) | v1.0.3 |
| code-server | 4.139.1 |
| Claude Code | 2.1.296 |
| LiteLLM (in-cluster) | v1.102.1 |
| Upstream model | `claude-5.5-sonnet` on the Liquid LiteLLM |
| kind / node kernel (observed) | 0.32.0 / 6.10.14-linuxkit |
