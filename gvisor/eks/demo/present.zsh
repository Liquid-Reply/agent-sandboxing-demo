# source this in the terminal you present from:  source demo/present.zsh
# Down / PageDown / Ctrl-N: next command from commands.txt on the prompt (not run). Enter runs it.
# Up / PageUp / Ctrl-P: previous command. demo-goto <n>: jump to line n of the list.
_DEMO_DIR=${0:A:h}
cd "$_DEMO_DIR/.." && source env.sh && cd "$_DEMO_DIR"
export GITHUB_REPO
if kubectl -n trusted get svc issue-server >/dev/null 2>&1; then
  ISSUE_URL=http://issue-server.trusted.svc.cluster.local:8080/repos/demo/issues/1
else
  ISSUE_URL=https://api.github.com/repos/$GITHUB_REPO/issues/1
fi
kubectl config set-context --current --namespace=sandboxes >/dev/null
unset HISTFILE
HISTSIZE=0
_demo_lines=("${(@f)$(grep -v -e '^#' -e '^$' commands.txt)}")
_demo_i=0
_demo-show() {
  BUFFER="${_demo_lines[$_demo_i]}"
  CURSOR=${#BUFFER}
}
demo-next() { (( _demo_i < ${#_demo_lines} )) && (( _demo_i++ )); _demo-show; }
demo-prev() { (( _demo_i > 1 )) && (( _demo_i-- )); _demo-show; }
demo-goto() { _demo_i=$(( $1 - 1 )); }
zle -N demo-next
zle -N demo-prev
for k in '^[[6~' '^[[B' '^[OB' '^N'; do bindkey "$k" demo-next; done
for k in '^[[5~' '^[[A' '^[OA' '^P'; do bindkey "$k" demo-prev; done
echo "ready: ${#_demo_lines} commands. Down/PageDown = next, Up/PageUp = previous, Enter = run"
