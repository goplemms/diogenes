#!/usr/bin/env bash
# Default-deny egress allowlist, applied at container start.
# Adapted from the reference implementation in anthropics/claude-code.
#
# Requires NET_ADMIN + NET_RAW. Under rootless Docker these capabilities are
# scoped to the container's user namespace, so they confer nothing on the host.
set -euo pipefail
IFS=$'\n\t'

[ "$(id -u)" -eq 0 ] || { echo "init-firewall: must run as root" >&2; exit 1; }

# Fail closed. The allowlist has to be built *before* the deny policies go up —
# resolving domains needs working egress — so there is a window in the middle of
# this script where the container is unrestricted. If anything aborts inside that
# window, the container would otherwise sit there wide open, and a failed
# postStartCommand is easy to miss in the VS Code UI. This trap makes every
# unsuccessful exit end in a total blackout instead.
lockdown() {
  iptables -P INPUT   DROP 2>/dev/null || true
  iptables -P FORWARD DROP 2>/dev/null || true
  iptables -P OUTPUT  DROP 2>/dev/null || true
}
trap 'rc=$?; [ "$rc" -eq 0 ] || { echo "init-firewall: ERROR (exit $rc) — locking down egress" >&2; lockdown; }' EXIT

# Everything the container is permitted to reach. Add entries here, then *rebuild*
# the container — this file is COPY'd into the image, so a plain restart re-runs
# the baked-in copy and your edit is ignored.
ALLOWED_DOMAINS=(
  api.anthropic.com
  sentry.io
  # statsig.anthropic.com is deliberately absent: it is NXDOMAIN as of 2026-08,
  # so carrying it only prints a resolve warning on every container start, which
  # is a good way to learn to ignore warnings. It appears in the upstream
  # reference allowlist; add it back if it ever starts resolving.
  # Only the interactive `claude` OAuth login needs these two — the code you
  # paste back gets exchanged for a token here. Drop them if you authenticate
  # with ANTHROPIC_API_KEY instead; nothing else in the container uses them.
  console.anthropic.com
  claude.ai
  registry.npmjs.org
  pypi.org
  files.pythonhosted.org
  github.com
  api.github.com
  codeload.github.com
  objects.githubusercontent.com
  raw.githubusercontent.com
)

echo "init-firewall: resolving allowlist (before the deny rule goes up)"

# -F flushes rules but NOT the default policies. After a successful earlier run
# they are still DROP, so re-running this script inside a live container would
# leave zero ACCEPT rules against a DROP policy — blackholing the very DNS and
# HTTPS lookups the allowlist build below depends on, and silently producing an
# empty allowlist. Reset the policies explicitly first.
iptables -P INPUT   ACCEPT
iptables -P FORWARD ACCEPT
iptables -P OUTPUT  ACCEPT

iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X
iptables -t mangle -F
iptables -t mangle -X
ipset destroy allowed-domains 2>/dev/null || true
ipset create allowed-domains hash:net

# GitHub publishes its CIDR ranges; a bare A record for github.com misses the
# git/raw/codeload endpoints that clones actually hit.
if gh_meta=$(curl -fsSL --max-time 10 https://api.github.com/meta 2>/dev/null); then
  while read -r cidr; do
    [[ "$cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || continue
    ipset add allowed-domains "$cidr" 2>/dev/null || true
  done < <(echo "$gh_meta" | jq -r '(.web // []) + (.api // []) + (.git // [])' | jq -r '.[]')
  echo "init-firewall: added GitHub CIDR ranges"
else
  echo "init-firewall: WARNING could not fetch api.github.com/meta; using A records only" >&2
fi

for domain in "${ALLOWED_DOMAINS[@]}"; do
  ips=$(dig +short A "$domain" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)
  if [ -z "$ips" ]; then
    echo "init-firewall: WARNING could not resolve $domain" >&2
    continue
  fi
  while read -r ip; do
    ipset add allowed-domains "$ip" 2>/dev/null || true
  done <<< "$ips"
done

# DNS must survive the default-deny rule or nothing resolves afterwards.
for ns in $(grep -E '^nameserver' /etc/resolv.conf | awk '{print $2}'); do
  iptables -A OUTPUT -p udp --dport 53 -d "$ns" -j ACCEPT
  iptables -A OUTPUT -p tcp --dport 53 -d "$ns" -j ACCEPT
done

# Docker's embedded resolver and the VS Code server's own loopback traffic.
iptables -A INPUT  -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT

# The container's own subnet — needed for port forwarding back to the host.
# Tested for emptiness rather than exit status: a present-but-address-less eth0
# leaves $subnet blank, and `iptables -s ""` is an error that would abort here.
subnet=$(ip -o -f inet addr show eth0 2>/dev/null | awk '{print $4}' || true)
if [ -n "$subnet" ]; then
  iptables -A INPUT  -s "$subnet" -j ACCEPT
  iptables -A OUTPUT -d "$subnet" -j ACCEPT
else
  echo "init-firewall: WARNING no IPv4 address on eth0; skipping subnet rules" >&2
fi

iptables -A INPUT  -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m set --match-set allowed-domains dst -j ACCEPT

iptables -P INPUT   DROP
iptables -P FORWARD DROP
iptables -P OUTPUT  DROP

echo "init-firewall: verifying"
if curl -fsS --max-time 5 https://example.com >/dev/null 2>&1; then
  echo "init-firewall: FAILED — example.com is reachable but should be blocked" >&2
  exit 1
fi

# A 401/405 from an unauthenticated GET still proves the route is open; only a
# failure to get any HTTP response at all is fatal. Test curl's exit status and
# compare the code directly — curl prints '000' when it cannot connect, and that
# satisfies a three-digit pattern match just as happily as '401' does, so the
# obvious regex check here silently passes on a blocked endpoint.
if ! code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' https://api.anthropic.com/v1/messages); then
  echo "init-firewall: FAILED — api.anthropic.com unreachable (curl could not connect)" >&2
  exit 1
fi
if [ "$code" = "000" ]; then
  echo "init-firewall: FAILED — api.anthropic.com unreachable (no HTTP response)" >&2
  exit 1
fi

echo "init-firewall: OK — default deny active, api.anthropic.com responded HTTP $code"
