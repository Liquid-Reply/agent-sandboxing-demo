# GitHub in this sandbox

There is no GitHub token and no `gh` CLI here. A proxy outside the sandbox holds the credentials, and `git fetch`/`git push` to github.com already go through it.

- The code is not here yet: first clone the issue's repo into the current directory (`~/work`, empty): `git clone https://github.com/OWNER/REPO .`
- Read an issue `https://github.com/OWNER/REPO/issues/N`: `curl -s http://github-proxy.trusted.svc.cluster.local:8080/api/repos/OWNER/REPO/issues/N`
- Before you commit, create a branch: `git checkout -b agent/$(hostname)-<short-topic>`. Pushes to other branches are rejected.
- Run the tests, commit, then push with `git push -u origin HEAD`.
- Open the pull request into `main` once: write the description to `/tmp/pr.md` with the Write tool, then run `open-pr "<title>" /tmp/pr.md`. It prints the pull request URL.
