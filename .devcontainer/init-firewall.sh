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
  ip6tables -P INPUT   DROP 2>/dev/null || true
  ip6tables -P FORWARD DROP 2>/dev/null || true
  ip6tables -P OUTPUT  DROP 2>/dev/null || true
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
  # EDGAR bulk archives (companyfacts.zip, submissions.zip — ~1.4 GB each), so an
  # ingest pipeline can be exercised against the live source instead of an
  # operator-uploaded copy. Public data, no credential involved.
  #
  # Two edges, both sharper here than for anything else on this list:
  #
  # This name is Akamai-fronted (www.sec.gov -> sec.gov.edgekey.net -> some
  # akamaiedge.net edge; which one depends on where you resolve it from, so
  # expect a different address here than the next person does). The README's
  # "allowlisting is by IP, not by name"
  # caveat is at its worst on Akamai, where a single edge address fronts a large
  # share of the CDN'd internet — so this entry widens the network-layer
  # reachable set considerably more than "the SEC is allowed" sounds. TLS SNI
  # still makes that hard to *use*, but do not read this line as one host.
  #
  # And those edge addresses rotate on a short TTL, while the ipset is built once
  # at container start. An in-flight transfer survives — the ESTABLISHED rule
  # carries it even after the address it is talking to has left the set — but any
  # *reconnect* is a fresh connection matched against the stale set, so a resumed
  # or retried download of a multi-gigabyte archive is the likely casualty.
  # Restart the container to re-resolve rather than hunting for a bug in the
  # downloader.
  #
  # data.sec.gov is deliberately absent. It is the JSON submissions/companyfacts
  # API, a separate Akamai property, and the bulk archives do not need it. Add it
  # if you switch off the zips, and accept a second Akamai range for it.
  #
  # Unrelated to this firewall but the first thing it gets blamed for: the SEC
  # rejects requests without a descriptive User-Agent, and a 403 from that looks
  # nothing like the hang or TLS timeout a blocked host produces. If you are
  # getting clean HTTP errors, the egress rules are working and the problem is
  # your headers.
  www.sec.gov
  # Google Cloud APIs, so the gcloud CLI in the image can do something. Egress
  # only — no credential is provisioned by any of this.
  #
  # Read this as five names and you will badly misjudge it. Measured, not
  # assumed: 74.125.126.95 answers for run and artifactregistry AND for
  # compute.googleapis.com and bigquery.googleapis.com. 172.253.155.95 answers
  # for oauth2, run and artifactregistry at once. Google fronts most of its API
  # surface from one shared anycast pool, so admitting these addresses admits a
  # large part of every other Google API at the network layer. SNI keeps that
  # awkward to use; it does not make it untrue. This is the README's
  # "allowlisting is by IP, not by name" caveat at its most concrete.
  #
  # storage.googleapis.com is the widest single grant here and does not share
  # that pool — it is its own frontend range. Note what it is: a general-purpose
  # read *and* write endpoint for any bucket on the internet, not just the ones
  # you have credentials for. In a sandbox whose stated job is limiting
  # exfiltration, that is the line to think hardest about, and the first to cut
  # if the lake can be read some other way.
  #
  # sts and iamcredentials are deliberately absent. They are only needed to
  # exchange or impersonate *inside* the container; mint a short-lived token
  # outside and pass it in as CLOUDSDK_AUTH_ACCESS_TOKEN and neither is reached.
  # sts also resolves onto the same addresses as www.googleapis.com, which fronts
  # Drive and Gmail, so adding it costs more than its name suggests.
  #
  # accounts.google.com is here for the same reason console.anthropic.com is:
  # an interactive OAuth login has to reach it. The broker below makes that
  # unnecessary for gcloud itself, but `gcloud auth login` and any application
  # OAuth flow run from in here still need it, so it is not optional once you
  # are doing either.
  #
  # It is a cheap line, unusually for this list. It resolves to its own address
  # (142.251.183.84 when measured) rather than joining the shared *.googleapis
  # anycast pool, so it does not drag in the API surface that run and
  # artifactregistry do.
  #
  # www.googleapis.com is still absent, deliberately. Some gcloud versions call
  # its userinfo endpoint to resolve an account email, so a login may want it —
  # but it shares addresses with sts, which is the overlap the note above gives
  # as the reason for leaving sts out. Adding it would quietly undo that, so it
  # waits for evidence something actually needs it rather than being added on
  # suspicion.
  accounts.google.com
  #
  # These rotate like any anycast frontend, and the ipset is built once at start.
  # Same failure shape as sec.gov above: a long-running command that reconnects
  # is the one that breaks.
  oauth2.googleapis.com
  run.googleapis.com
  storage.googleapis.com
  logging.googleapis.com
  artifactregistry.googleapis.com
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
#
# .api and .git only, and 185.199.108.0/22 skipped within those.
#
# That /22 is GitHub's Fastly-fronted asset range. Importing it makes every
# *.github.io site on the internet fetchable from the sandbox — a general
# purpose channel for pulling payloads or instructions in, far wider than
# "GitHub is allowed" sounds. Note it appears under BOTH .web and .git, so
# excluding the .web key alone does nothing; it has to be filtered by value.
#
# raw.githubusercontent.com and objects.githubusercontent.com live in the same
# /22 but keep working, because the A-record loop below adds their specific
# addresses. The tradeoff: if those addresses rotate mid-session the allowlist
# goes stale until this script re-runs — true of every name here, just more
# likely on a CDN.
#
# Be clear-eyed about the size of the win. raw.githubusercontent.com still
# serves any file in any public repo, so arbitrary-content ingest is not closed,
# only narrowed. Drop that domain too if you want it actually shut.
GH_EXCLUDE_CIDR='185.199.108.0/22'
if gh_meta=$(curl -fsSL --max-time 10 https://api.github.com/meta 2>/dev/null); then
  while read -r cidr; do
    [[ "$cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || continue
    [ "$cidr" = "$GH_EXCLUDE_CIDR" ] && continue
    ipset add allowed-domains "$cidr" 2>/dev/null || true
  done < <(echo "$gh_meta" | jq -r '(.api // []) + (.git // [])' | jq -r '.[]')
  echo "init-firewall: added GitHub CIDR ranges (api + git, minus Pages)"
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

# And DNS to anywhere, because the loop above is not sufficient on a
# user-defined Docker network — which is what this container joins in order to
# reach the metadata broker.
#
# On the default bridge, resolv.conf lists real upstream resolvers, so the loop
# authorises them and everything works. On a user-defined network Docker
# replaces that with its own embedded resolver at 127.0.0.11, so the loop only
# ever adds a loopback rule. The embedded resolver then forwards queries to the
# real upstream servers from inside this namespace, that forwarding matches no
# ACCEPT rule, and every name lookup fails the moment the deny policy goes up.
#
# The failure is maximally confusing: the allowlist builds correctly, because it
# is built before the deny rules, and then the verification curl cannot resolve
# anything and reports the allowlisted host as unreachable. Which is exactly the
# fail-closed lockdown, triggered by DNS rather than by the thing being tested.
#
# This widens nothing that was not already open. The README is explicit that DNS
# is an unclosed covert channel here — arbitrary lookups already left this
# container, since resolution has to survive the deny rules for anything to
# work. This makes the rule match that reality on both network types instead of
# only one.
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
iptables -A OUTPUT -p tcp --dport 53 -j ACCEPT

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

# The metadata broker needs no rule of its own. It runs as a peer container on
# the same user-defined network (see run-gcp-broker.sh), so it sits inside the
# subnet the rule above already permits, and Docker's embedded DNS — which
# resolves the `gcp-broker` name — answers on 127.0.0.11, covered by the
# loopback rule.
#
# This is narrower than the arrangement it replaced. That version ran the broker
# on the host and had to open a port on the default gateway to reach it; the
# host is now not reachable from here at all.
if [ -n "${subnet:-}" ]; then
  echo "init-firewall: broker reachable via the container network ($subnet)"
fi

iptables -A INPUT  -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
# HTTP(S) only, rather than every port and protocol to those addresses. The
# allowlist is a set of IPs, and an IP that serves a package registry may also
# be running services you never intended to expose the sandbox to.
#
# Note this means SSH git remotes (port 22) will not work. That is consistent
# with the design — the container has no host SSH keys to authenticate with —
# but if you generate a key inside and want `git@github.com:` remotes, add 22
# to the port list below.
iptables -A OUTPUT -p tcp -m multiport --dports 80,443 \
  -m set --match-set allowed-domains dst -j ACCEPT

iptables -P INPUT   DROP
iptables -P FORWARD DROP
iptables -P OUTPUT  DROP

# IPv6 gets a blanket deny, not a parallel allowlist: the ipset above is
# hash:net in the inet family, so it holds no v6 addresses and could not
# authorise v6 traffic even if we wanted it to.
#
# This is not hypothetical tidiness. Everything above configures *iptables*
# only. A container with a v6 address and no ip6tables rules routes around the
# entire allowlist, and nothing anywhere reports an error — the v4 rules still
# look perfectly correct. Docker does not enable IPv6 by default today, which
# is the only reason this was not already a hole.
if ip6tables -L -n >/dev/null 2>&1; then
  ip6tables -P INPUT   ACCEPT   # reset before flushing, same reason as IPv4
  ip6tables -P FORWARD ACCEPT
  ip6tables -P OUTPUT  ACCEPT
  ip6tables -F
  ip6tables -X
  ip6tables -A INPUT  -i lo -j ACCEPT
  ip6tables -A OUTPUT -o lo -j ACCEPT
  ip6tables -P INPUT   DROP
  ip6tables -P FORWARD DROP
  ip6tables -P OUTPUT  DROP
  echo "init-firewall: IPv6 default-deny applied"
else
  echo "init-firewall: NOTE ip6tables unavailable; no IPv6 stack to restrict" >&2
fi

echo "init-firewall: verifying"
if curl -fsS --max-time 5 https://example.com >/dev/null 2>&1; then
  echo "init-firewall: FAILED — example.com is reachable but should be blocked" >&2
  exit 1
fi

# Check resolution separately first. A DNS failure and a blocked route both
# surface as "curl could not connect", and they have nothing to do with each
# other: one means the port 53 rules are wrong, the other means the allowlist
# is. Reporting them identically sends you looking at the allowlist for a
# problem that is not there — which is precisely what happened when this
# container moved onto a user-defined network.
if ! getent hosts api.anthropic.com >/dev/null 2>&1; then
  echo "init-firewall: FAILED — cannot resolve api.anthropic.com." >&2
  echo "init-firewall:   DNS is broken, not egress. The allowlist is probably fine." >&2
  echo "init-firewall:   Check the port 53 rules; on a user-defined Docker network" >&2
  echo "init-firewall:   resolv.conf lists only Docker's embedded resolver." >&2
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
