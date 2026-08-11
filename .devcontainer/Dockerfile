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
#
# Installed via the apt repo with a pinned keyring, the same shape as gh above,
# rather than NodeSource's `curl … | setup_22.x | bash` one-liner. That one-liner
# hands a remote script root at build time with no opportunity to inspect it —
# the exact pattern this project's README tells you to be wary of. Trusting a
# signed apt repository is a meaningfully smaller ask than trusting whatever
# that URL returns today.
RUN mkdir -p -m 755 /etc/apt/keyrings && \
    curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
        -o /etc/apt/keyrings/nodesource.asc && \
    chmod go+r /etc/apt/keyrings/nodesource.asc && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/nodesource.asc] https://deb.nodesource.com/node_22.x nodistro main" \
        > /etc/apt/sources.list.d/nodesource.list && \
    apt-get update && apt-get install -y nodejs && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

RUN npm install -g @anthropic-ai/claude-code

# Google Cloud CLI — `gcloud`, and the `gsutil`/`gcloud storage` commands with it.
#
# Same shape as gh and nodejs above: pinned keyring, signed apt repo. Google
# documents a `curl … install_google_cloud_sdk.bash | bash` installer first, and
# it is rejected here for exactly the reason the Node comment gives — it hands a
# remote script root at build time with no chance to read it.
#
# gnupg is installed here rather than in the base layer purely to keep that
# layer's cache valid; --dearmor needs it, and the key is served armoured
# (verified: RSA 2048, 35BAA0B33E9EB396F59CA838C0BA5CE6DC6315A3, "Artifact
# Registry Repository Signer", and it does sign the cloud-sdk InRelease).
#
# This is the one genuinely fat layer here: ~480 MiB installed on amd64, ~390 on
# arm64, against a base image that is otherwise deliberately thin. The optional
# components — app-engine, the emulators, anthos, kubectl — are separate
# google-cloud-cli-* packages and only Suggests, so --no-install-recommends
# keeps every one of them out. gsutil is not among them; it ships in the base
# package alongside `gcloud storage`.
#
# Nothing here needs an ALLOWED_DOMAINS entry: init-firewall.sh runs as
# postStartCommand, so image builds happen long before any egress rule exists.
#
# Runtime is the opposite, and worth being blunt about — *.googleapis.com is not
# on the allowlist, and no credential is provisioned, so every gcloud command
# that talks to Google will hang until it times out. That is the firewall working
# as designed, not a broken install. This layer is the tooling half only;
# allowing that egress, and deciding how a credential should reach this
# container, are separate calls that have deliberately not been made here.
RUN apt-get update && export DEBIAN_FRONTEND=noninteractive && \
    apt-get install -y --no-install-recommends gnupg && \
    mkdir -p -m 755 /etc/apt/keyrings && \
    curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
        | gpg --dearmor -o /etc/apt/keyrings/cloud.google.gpg && \
    chmod go+r /etc/apt/keyrings/cloud.google.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
        > /etc/apt/sources.list.d/google-cloud-sdk.list && \
    apt-get update && apt-get install -y --no-install-recommends google-cloud-cli && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

# Set as ENV rather than with `gcloud config set`, which would write to
# ~/.config/gcloud. /root is a named volume, so anything this image writes under
# it is masked at runtime by the volume's own contents and the setting would
# silently not apply. ENV is not on that path and survives.
#
# Both of these disable a network call, which is the point: the update check and
# the usage ping reach for a host the allowlist does not carry, so left on they
# turn every single gcloud invocation into a timeout.
#
# gcloud's own state still lands in ~/.config/gcloud on the home volume, which is
# the same bargain gh and Claude Code already make here — a login persists across
# rebuilds, and `docker volume rm agent-sandbox-home` is what revokes it locally.
ENV CLOUDSDK_CORE_DISABLE_USAGE_REPORTING=true \
    CLOUDSDK_COMPONENT_MANAGER_DISABLE_UPDATE_CHECK=true

COPY init-firewall.sh /usr/local/bin/init-firewall.sh
RUN chmod +x /usr/local/bin/init-firewall.sh

# Bash's default HISTFILE is /root/.bash_history, and /root is a named volume,
# so history survives rebuilds without any special handling here.
RUN mkdir -p /workspace
