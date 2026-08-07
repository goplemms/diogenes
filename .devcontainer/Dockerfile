FROM mcr.microsoft.com/devcontainers/base:ubuntu-24.04

# iptables/ipset back the egress allowlist; dnsutils+jq are used to build it.
RUN apt-get update && export DEBIAN_FRONTEND=noninteractive && \
    apt-get install -y --no-install-recommends \
        iptables ipset iproute2 dnsutils jq \
        ca-certificates curl git less man-db \
        ripgrep fd-find \
        python3 python3-venv python3-pip && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

# GitHub CLI — the sanctioned way code gets in and out of the sandbox, since no
# host credentials are mounted. Authenticate once with `gh auth login`; the
# token persists in the agent-sandbox-home volume.
RUN mkdir -p -m 755 /etc/apt/keyrings && \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg && \
    chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list && \
    apt-get update && apt-get install -y gh && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

# Node 22 — Claude Code ships as an npm package.
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && \
    apt-get install -y nodejs && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

RUN npm install -g @anthropic-ai/claude-code

COPY init-firewall.sh /usr/local/bin/init-firewall.sh
RUN chmod +x /usr/local/bin/init-firewall.sh

# Bash's default HISTFILE is /root/.bash_history, and /root is a named volume,
# so history survives rebuilds without any special handling here.
RUN mkdir -p /workspace
