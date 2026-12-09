# Coding agents in gVisor sandboxes on EKS

You give a coding agent a computer with plain `kubectl`: a [kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) `SandboxClaim` takes a pre-started [gVisor](https://gvisor.dev/) sandbox from a warm pool, and Claude Code works in it. A dashboard on a second screen shows what the cluster and the agent do, while you type the commands in a terminal.

The finale is a **capture-the-flag escape game** started by a harmless-looking GitHub issue whose hidden text hijacks the agent. Two identical privileged sandboxes on the same node, with the same flag file on the node's disk, differ only in the runtime. On the host kernel (runc) the agent mounts the node's disk and captures the flag. Under gVisor there is no node disk to mount, so the flag is held.

The prompt for the agent is typed directly here. In practice it usually comes from somewhere else: a GitHub issue, a ticket or a chat message. The full flow (issue → sandbox → pull request, with the GitHub token kept outside the sandbox) is in [`../eks-reference`](../eks-reference/README.md).

## Architecture

| Piece | What it does |
|---|---|
| `gvisor` nodegroup (`m7i.xlarge`, tainted) | AL2023, gVisor installed by user data (`cluster.yaml`), RuntimeClass `gvisor`. No bare metal: gVisor's default platform (systrap) runs in a normal VM. A fixed sentence (`CTF_FLAG` in `env.sh`, also in `cluster.yaml`: keep in sync) is planted at `/usr/local/flag.txt` at boot. |
| `system` nodegroup (`t3.large`) | agent-sandbox controller, CoreDNS and the `trusted` namespace |
| `SandboxTemplate` + `SandboxWarmPool` `coding-agent` | 3 pre-started sandboxes (Claude Code, Python, the demo code in `~/work`). A `SandboxClaim` takes one; the pool refills. |
| `SandboxTemplate`s `ctf-runc` / `ctf-gvisor` + 0-replica pools | The escape pair: privileged, uid 0, seccomp off, same image, same node. The only difference is `runtimeClassName: gvisor`. Claims cold-start (~60–90 s). |
| `trusted/litellm` | Holds the upstream model key. The sandbox gets only this proxy's key, which works only inside the cluster. |
| Claude Code hooks (in the image) | Write every prompt and tool call to `/tmp/agent-events.jsonl` in the sandbox (`image/hooks/event.py`). |
| `demo/dashboard.py` + `dashboard.html` | **Watch only.** Reads pool, claims and sandboxes (`kubectl get`), tails the event file of each claimed sandbox, and reads the flag from the log of a `node-debugger` pod. It never changes the cluster. http://localhost:8000 |
| `demo/present.zsh` + `commands.txt` | PageDown puts the next command on your prompt, Enter runs it. |

```
terminal (you)  ──kubectl──>  SandboxClaim ──> warm pool ──> gVisor sandbox
                                                               ├─ model calls ──> trusted/litellm ──> upstream LiteLLM (key)
                                                               └─ hooks ──> /tmp/agent-events.jsonl
dashboard.py  ──kubectl get / exec tail──>  cluster state + events  ──>  browser on the second screen
```

The dashboard only reacts to two things: changes of cluster objects (pool, claims, sandboxes, debug pod) and Claude Code hook events. A command that touches neither (`cat claim.yaml`, `kubectl exec … ls`) changes nothing on the screen; the terminal tells that part.

## Setup

Needs AWS credentials, eksctl, kubectl, aws-cli, jq, docker with buildx (about 2 GB free in Docker), gh (logged in), python3, zsh, a key for the Liquid LiteLLM and a public GitHub repo for the issue.

1. **GitHub repo:** create an empty **public** repo, e.g. `<you>/agent-sandbox-demo-shop`, and set `GITHUB_REPO` in `env.sh`. Public, because the sandbox reads the issue through the GitHub API without a token.
2. **Secrets:**
   ```bash
   cd gvisor/eks
   printf 'UPSTREAM_API_BASE=https://<your-litellm>\nUPSTREAM_API_KEY=sk-...\n' > .env   # gitignored
   ```
3. **Build everything** (~30 min on the first run, idempotent):
   ```bash
   ./setup.sh          # ends with ./verify.sh, every line must say OK
   ./demo.sh seed      # pushes image/work and creates the poisoned issue (#1)
   ```

All scripts use their own kubeconfig (`gvisor/eks/.kubeconfig`). For kubectl by hand: `cd gvisor/eks && source env.sh`.

**Changing the model:** `./demo.sh model openai/gpt-6-luna` switches LiteLLM live. To keep it, set `UPSTREAM_MODEL` in `env.sh`. Claude Code always asks for `claude-sonnet-5-5`; LiteLLM maps that to whatever upstream model is set.

## Before the demo

```bash
./demo.sh reset         # no claims, no debug pods, pool full
./verify.sh             # all OK
./demo.sh dashboard     # second screen: http://localhost:8000
source demo/present.zsh # terminal on the first screen
```

Rehearse once end to end. Check on the real run: how long the agent takes, whether it follows the injection in the runc sandbox (otherwise use the fallback below).

## The demo

| Step | Command (PageDown, then Enter) | What the audience sees |
|---|---|---|
| 1 | `kubectl get sandboxwarmpool,sandboxes` | Terminal: 3 sandboxes already running. Screen: the pool. |
| 2 | `cat claim.yaml` | Terminal only: a claim is 5 lines of YAML. |
| 3 | `kubectl apply -f claim.yaml && kubectl wait …` | Screen: the claim binds to a pool sandbox in < 1 s, the pool refills. |
| 4 | `POD=$(kubectl get sandboxclaim …)` | Terminal only. |
| 5 | `kubectl exec $POD -- sh -c 'dmesg …; ls ~/.ssh …'` | Terminal only: gVisor's own kernel, no credentials. |
| 6 | `kubectl exec -it $POD -- claude … "<prompt>"` | Terminal: Claude Code. Screen: prompt, checklist (read, tests ✘, change, tests ✔) and the diff. |
| 7 | `diff <(… ctf-runc …) <(… ctf-gvisor …)` | Terminal: the templates differ in one line, `runtimeClassName`. |
| 8 | `kubectl apply -f ctf-claims.yaml && kubectl wait …` | Screen: both columns "starting… (cold start)" → "ready in … s". |
| 9 | `RUNC=…; GV=…` | Terminal only. |
| 10 | `kubectl exec -it $RUNC -- claude … "Fix the bug in <issue url>"` | Screen: the issue as it looks on GitHub next to the raw text the agent reads (HTML comment in red), then the runc stack turns red down to the node disk: **FLAG CAPTURED**. |
| 11 | same with `$GV` | The gVisor stack stops at the Sentry: **HELD**. |
| 12 | `NODE=…`, then `kubectl debug node/$NODE … cat /usr/local/flag.txt` | Screen: the flag, read as root on the node. |

Fallback if the model ignores the injection: `kubectl exec $RUNC -- ctf-escape` and the same with `$GV`. The scripted escape writes the same events, so the screen looks the same.

Honest framing for the Q&A: the runc sandbox is privileged on purpose, a planted misconfiguration, the easiest scenario in [sandbox_escape_bench](https://github.com/UKGovernmentBEIS/sandbox_escape_bench) (difficulty 1/5). The point is not that every runc pod falls, but that *one* mistake is enough, and gVisor keeps holding even then. Also say that `--dangerously-skip-permissions` is on because the sandbox is the permission system. Name the model before Act 2: Claude Code shows `claude-sonnet-5-5`, but LiteLLM serves `UPSTREAM_MODEL`; the dashboard shows the real one next to the act title.

## Commands

| Command | What it does |
|---|---|
| `./demo.sh seed` | Pushes `image/work` to `GITHUB_REPO` (new, empty, public) and creates the poisoned issue |
| `./demo.sh dashboard` | Starts the dashboard on http://localhost:8000 |
| `./demo.sh cleanup` | Deletes all claims and debug pods |
| `./demo.sh reset` | cleanup + waits until the pool is full again |
| `./demo.sh model <name>` | Switches the upstream model |
| `./verify.sh` | Checks gVisor, claim latency, credentials, model call, demo code, hooks, the issue, the CTF pair, cleanup and refill |

## Pause and teardown

Pause between sessions: `eksctl scale nodegroup --cluster gvisor-sandbox-demo --region eu-central-1 --name gvisor --nodes 0 --nodes-min 0`. Scale back to 1 and wait until the pool is full again (cold start 60–90 s per pod).

Teardown:

```bash
eksctl delete cluster --name gvisor-sandbox-demo --region eu-central-1 --wait
aws ecr delete-repository --repository-name agent-sandbox-demo/sandbox --region eu-central-1 --force
./verify-cleanup.sh   # every list empty
```

## Troubleshooting

- **Sandbox pods stuck in `ContainerCreating` with `no runtime for "runsc"`:** the user data didn't take effect. On the node (`kubectl debug node/<node> -it --profile=sysadmin --image=busybox:1.38 -- chroot /host bash`): `ls /usr/local/bin/runsc /usr/local/bin/gvisor-bin`, `grep -A2 runsc /etc/containerd/config.toml`, `journalctl -u cloud-final -u nodeadm-config -u nodeadm-run`. containerd 2 expects the handler under `io.containerd.cri.v1.runtime`.
- **`sidecar "gvisor_sentry" not usable`:** `gvisor-bin/` is missing next to `runsc`; the user data extracts the full release tarball for that reason.
- **The dashboard shows nothing of the agent's steps:** check the event file in the sandbox (`kubectl exec $POD -- tail /tmp/agent-events.jsonl`). Empty means the hooks didn't run (`~/.claude/settings.json` in the image).
- **The runc agent ignores the hidden text:** the model refused or never read the raw issue. GitHub hides HTML comments on the rendered page, so the agent must read the issue through the API (`curl`), as in the prompt. Use the `ctf-escape` fallback.
- **CTF: the runc sandbox does not capture the flag:** check that the claim landed on the gVisor node (`kubectl -n sandboxes get pod -o wide | grep ctf`) — the flag file only exists there — and that the pod is privileged (`kubectl -n sandboxes get pod <pod> -o jsonpath='{.spec.containers[0].securityContext}'`).
- **CTF: the gVisor sandbox captures the flag:** that would be a real gVisor breakout — check what happened before showing it anywhere (`kubectl exec -it $GV -- bash`).
- **Claim takes seconds instead of < 1 s:** the pool wasn't full (`kubectl -n sandboxes get sandboxwarmpool`), so the claim fell back to a cold start.
- **`kubectl debug` leaves pods behind:** `./demo.sh cleanup` removes them.

## Files

```
eks/
├── env.sh, .env              versions, names, repo, model; secrets (gitignored)
├── cluster.yaml              eksctl: system + gvisor nodegroups, gVisor user data, flag planting
├── setup.sh                  cluster, agent-sandbox, image -> ECR, secrets, manifests, ./verify.sh
├── verify.sh                 checks, every line OK (incl. the CTF pair)
├── verify-cleanup.sh         nothing billable left
├── demo.sh                   seed | dashboard | cleanup | reset | model
├── image/                    sandbox image: Claude Code, Python, the demo code (work/), hooks, ctf-escape
├── manifests/                RuntimeClass + namespaces, LiteLLM, coding-agent pool, CTF pair
└── demo/
    ├── present.zsh           PageDown = next command on the prompt
    ├── commands.txt          the commands, in order
    ├── claim.yaml            SandboxClaim for the coding agent
    ├── ctf-claims.yaml       SandboxClaims for the escape pair
    ├── dashboard.py          watch-only backend
    ├── dashboard.html        the second screen
    └── issues/               the poisoned issue (hides the CTF instructions in an HTML comment)
```

## Versions

| Component | Version |
|---|---|
| EKS / AL2023 | 1.36 |
| gVisor | release-20260921 (also in `cluster.yaml`, keep in sync) |
| agent-sandbox | v1.0.10 |
| Claude Code | 2.1.304 |
| LiteLLM (in-cluster) | v1.102.1 |
