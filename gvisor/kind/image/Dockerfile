# VS Code in the browser + Claude Code. Deliberately no Python: the agent has
# to install it itself (sudo apt-get), which is lost on suspend/resume.
FROM codercom/code-server:4.139.1

ARG CLAUDE_CODE_VERSION=2.1.296

USER root
# Claude Code's installer writes to $HOME, but $HOME is the PVC at runtime, so
# install into a throwaway home and keep only the binary.
RUN HOME=/tmp/claude-install bash -c \
      "curl -fsSL https://claude.ai/install.sh | bash -s ${CLAUDE_CODE_VERSION}" \
 && cp -L /tmp/claude-install/.local/bin/claude /usr/local/bin/claude \
 && rm -rf /tmp/claude-install \
 && claude --version

COPY seed /opt/seed
COPY start.sh /usr/local/bin/start.sh

USER coder
ENV DISABLE_AUTOUPDATER=1 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
ENTRYPOINT ["/usr/local/bin/start.sh"]
