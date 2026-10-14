#!/bin/bash
# Entrypoint of the sandbox. $HOME is the Sandbox's PVC, everything else is
# the container's root filesystem and starts fresh after suspend/resume.
set -euo pipefail

PROJECT="$HOME/pricing"

# First boot only: the project, plus Claude Code's first-run answers (theme,
# security notes, folder trust, bypass-permissions warning) so the agent
# starts straight away.
if [ ! -d "$PROJECT" ]; then
  git config --global user.name "Developer"
  git config --global user.email "dev@sandbox.local"
  git config --global init.defaultBranch main

  cp -r /opt/seed "$PROJECT"
  git -C "$PROJECT" init -q
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "Initial import"

  mkdir -p "$HOME/.claude"
  cat > "$HOME/.claude.json" <<EOF
{"hasCompletedOnboarding": true, "theme": "dark", "bypassPermissionsModeAccepted": true,
 "projects": {"$PROJECT": {"hasTrustDialogAccepted": true}}}
EOF
  echo '{"skipDangerousModePermissionPrompt": true}' > "$HOME/.claude/settings.json"

  # Make it obvious on screen that this is the sandbox: red title and status
  # bar, tab title, red prompt. VS Code's own AI features off, so nobody
  # wonders whether Copilot did the fix.
  mkdir -p "$HOME/.local/share/code-server/User"
  cat > "$HOME/.local/share/code-server/User/settings.json" <<'EOF'
{
  "chat.disableAIFeatures": true,
  "window.title": "sandbox-example · gVisor · ${activeEditorShort}",
  "workbench.colorCustomizations": {
    "titleBar.activeBackground": "#b3261e", "titleBar.activeForeground": "#ffffff",
    "titleBar.inactiveBackground": "#8c1d18", "titleBar.inactiveForeground": "#ffffffcc",
    "statusBar.background": "#b3261e", "statusBar.foreground": "#ffffff"
  }
}
EOF
  cp /etc/skel/.bashrc /etc/skel/.profile "$HOME/"
  cat >> "$HOME/.bashrc" <<'EOF'
PS1='\[\e[1;31m\]\u@\h (gVisor)\[\e[0m\]:\w\$ '
EOF
fi

exec code-server --bind-addr 0.0.0.0:13337 --auth none --disable-telemetry \
  --disable-update-check "$PROJECT"
