FROM python:3.14-slim

ARG CLAUDE_CODE_VERSION=2.1.304

RUN apt-get update \
 && apt-get install -y --no-install-recommends git curl ca-certificates procps \
 && rm -rf /var/lib/apt/lists/*

RUN HOME=/tmp/claude-install bash -c \
      "curl -fsSL https://claude.ai/install.sh | bash -s ${CLAUDE_CODE_VERSION}" \
 && cp -L /tmp/claude-install/.local/bin/claude /usr/local/bin/claude \
 && rm -rf /tmp/claude-install \
 && claude --version

COPY work/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt && rm /tmp/requirements.txt

RUN useradd -m -u 1000 -s /bin/bash agent
COPY --chown=agent:agent home/ /home/agent/
COPY --chown=agent:agent hooks/ /home/agent/hooks/
COPY --chown=agent:agent work/ /home/agent/work/
COPY --chmod=755 ctf-escape.sh /usr/local/bin/ctf-escape

USER agent
WORKDIR /home/agent/work
ENV HOME=/home/agent \
    PATH=/home/agent/.local/bin:$PATH \
    IS_SANDBOX=1 \
    DISABLE_AUTOUPDATER=1 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1
RUN git init -q -b main . && git add -A && git commit -qm "Initial import"
CMD ["sleep", "infinity"]
