# diogenes

A containerised environment for running Claude Code against repos you have
cloned but do not fully trust, on rootless Docker.

Named for the philosopher who lived in a ceramic jar, owned almost nothing, and
wanted nothing from outside it. That is roughly the security posture: the
container has no bind mounts, no host credentials, and no route to the host
filesystem — it needs nothing out there, so nothing out there is exposed to it.

This repo is **the harness, not a project**. You open *this* folder in VS Code
and reopen it in a container; the repos you actually want to work on get cloned
inside, under `/workspace`.

## Requirements

- Ubuntu 24.04 — the rootless install is Ubuntu-specific and the script refuses
  to run elsewhere rather than half-installing. See its header for why.
- VS Code with the **Dev Containers** extension.
- `sudo` for the one-time install. Nothing after that needs root on the host.

## Setup (once per machine)

```bash
git clone https://github.com/goplemms/diogenes && cd diogenes
bash install-rootless-docker.sh     # needs your sudo password
```

Then open this folder in VS Code and run **Dev Containers: Reopen in Container**
from the command palette. First build takes a few minutes; later rebuilds are
seconds, because the expensive layers are cached below the parts you edit.

> Yes — this contradicts "never Reopen in Container on a cloned repo" below, and
> deliberately so. That rule is about *untrusted* repos defining their own
> sandbox. This one is the sandbox, and it is yours. Every other repo gets cloned
> *inside* it.

Inside the container:

```bash
gh auth login          # scoped token, stored in a volume, never on the host
claude                 # log in once; persists in a volume too
```

## Daily use

```bash
cd /workspace
gh repo clone owner/name
cd name
claude
```

## Volumes

Two, both on the host's Docker storage, neither reachable as a host path from
inside the container:

| Volume | Holds | Removing it means |
|---|---|---|
| `agent-sandbox-workspace` | `/workspace` — the repos you clone | You lose uncommitted work. Logins survive. |
| `agent-sandbox-home` | `/root` — Claude Code and `gh` credentials, shell history | You log in again. Repos survive. |

The `agent-sandbox-` prefix predates the repo name and is kept deliberately.
Renaming a volume does not move it — Docker would create a new empty one and
quietly orphan every repo in the old one. Not worth it for cosmetics.

`/root` is one volume rather than one per tool because the state is not all in
tidy directories: Claude Code keeps credentials in `~/.claude/` but onboarding
state in the `~/.claude.json` *file*, and a volume cannot be mounted over a
single file. The tradeoff is that later image builds can no longer change
anything under `/root`; `docker volume rm agent-sandbox-home` re-seeds it from
the image.

```bash
docker volume ls | grep agent-sandbox
```

## What this actually protects against

The threat model is an **errant or prompt-injected agent**, not a determined
attacker with kernel exploits.

| Control | Effect |
|---|---|
| Rootless daemon | A container escape yields your unprivileged user, not root. `/etc`, `/boot`, `/usr`, package state and other users stay intact. |
| Fail-closed firewall | Any error while building the allowlist locks egress down completely rather than leaving the container unrestricted. |
| No bind mounts at all | There is no path from the container to the host filesystem. Not `$HOME`, not `~/.ssh`, not `~/.aws`. |
| No `/var/run/docker.sock` | Closes the one-command escape (`docker run -v /:/host --privileged`). This single omission matters more than everything else here. |
| Egress allowlist | Default-deny on IPv4 *and* IPv6, TCP 80/443 only. Reachable: `api.anthropic.com`, `console.anthropic.com`, `claude.ai`, `sentry.io`, npm, PyPI, GitHub's API and git ranges, `www.sec.gov` for EDGAR's bulk archives, and five Google Cloud API hosts (see below — that grant is wider than it reads). Limits exfiltration if a repo carries a prompt injection. The exact list is `ALLOWED_DOMAINS` in `.devcontainer/init-firewall.sh` — that file is the authority, not this table. |
| No host credentials | Nothing to steal but a scoped GitHub token you can revoke. Host credentials are not *withheld* so much as invisible: with no bind mounts, the container cannot read `~/.config/gh` or `~/.ssh` even if they exist. |
| `--memory` / `--cpus` / `--pids-limit` | A runaway build or fork bomb cannot take the machine down. |
| Install script refuses to run in a container | It sits at the repo root, so it is visible from inside the sandbox. Running it there would be docker-in-docker. It checks `/.dockerenv` and exits. |

## What it does not protect against

Read this part. The guarantees have real edges.

- **A container shares the host kernel.** This is a strong boundary against
  mistakes and a moderate one against attacks. If you need a genuine security
  boundary, that is a VM, not a container.
- **The agent runs as root with `NET_ADMIN`, so it can rewrite its own firewall
  rules.** The egress allowlist is a solid guardrail against accidental
  exfiltration and casual injection, but it is not a wall against an agent
  actively trying to get around it. Enforcing egress *outside* the container —
  an allowlisting proxy on an `internal: true` Docker network — is the fix if
  you ever want that to be airtight.
- **Anything inside the container can leave it** via the allowlisted domains,
  including your Claude Code token and GitHub token. Anthropic's own guidance is
  explicit that dev containers do not prevent exfiltration by a malicious repo.
- **DNS is an open covert channel.** Name resolution has to survive the deny
  rules or nothing works, so arbitrary lookups leave the container. The rule is
  now port 53 to anywhere, rather than to the servers named in `resolv.conf`:
  on a user-defined Docker network — which this container joins to reach the
  metadata broker — `resolv.conf` lists only Docker's embedded resolver, and
  that resolver's forwarding to the real upstream servers matched no rule, so
  every lookup failed the moment the deny policy went up. The channel was
  already open; the rule now says so on both network types instead of one. Data encoded
  into subdomain labels and read off an attacker-controlled authoritative
  nameserver bypasses the allowlist entirely. Verified reachable here — an
  arbitrary `TXT` query returns real answers. Closing this means running your
  own resolver that only answers for allowlisted names, which is a bigger build
  than this file.
- **Allowlisting is by IP, not by name.** Domains are resolved once at startup
  and their addresses added to an ipset. Anything else sharing those addresses —
  common on CDNs, where one IP fronts thousands of sites — is reachable at the
  network layer. TLS SNI usually makes that unhelpful to an attacker, but it is
  a real edge, and it means the allowlist is broader than it reads. Two entries
  make this concrete rather than theoretical. `www.sec.gov` resolves into Akamai,
  so that one line admits an edge address fronting a large share of the CDN'd
  internet. The Google API hosts share one anycast pool, so listing five of them
  admits addresses that also answer for Google APIs nobody asked for — measured
  here, the same address serves `run`, `artifactregistry`, `compute` and
  `bigquery`.
- **Nothing is version-pinned.** The base image is tracked by tag rather than
  digest, and `gh`, `nodejs`, `google-cloud-cli` and `@anthropic-ai/claude-code`
  all float. That is
  a deliberate trade — you get security patches without maintenance — but builds
  are not reproducible, and a compromised upstream would land silently. Pin them
  if your threat model includes supply-chain attacks on those publishers.
- **Never "Reopen in Container" on a cloned repo.** A repo's own
  `devcontainer.json` is untrusted code: it runs its `Dockerfile` and
  `postCreateCommand` at build time, and its `runArgs` can request
  `--privileged` or mount the Docker socket, silently overriding every control
  in this file. Clone repos *into* this sandbox; never let their container
  config drive the harness.

## Adjusting the allowlist

Edit `ALLOWED_DOMAINS` in `.devcontainer/init-firewall.sh`, then run **Dev
Containers: Rebuild Container**. A rebuild, not a restart: the `Dockerfile`
`COPY`s the script into the image, so a restart re-runs the copy that is already
baked in and your edit has no effect. (The *rules* are rebuilt from scratch on
every start — it is the *script* that needs a new image.)

To confirm the state:

```bash
iptables -L OUTPUT -n --line-numbers
ipset list allowed-domains | head -20
```

Blocked traffic usually surfaces as a hang or a TLS timeout rather than a clean
error, so check here first when something inexplicably will not download.

## Google Cloud CLI

`gcloud` (and `gsutil`, which ships with it) are in the image — about 480 MiB
installed, easily the largest thing in it. Five Google API hosts are on the
egress allowlist so the CLI can reach them, and credentials come from a broker
running in a container of its own rather than from anything stored in here —
see below.

**The egress grant is much wider than its five names.** `*.googleapis.com`
cannot be expressed — the allowlist resolves names to addresses at startup and
has no wildcard — so hosts are listed individually, but Google fronts most of
its API surface from one shared anycast pool. Measured from inside the sandbox,
a single address answers for `run` and `artifactregistry` *and* for
`compute.googleapis.com` and `bigquery.googleapis.com`. Listing five names
admits a large part of every Google API at the network layer. TLS SNI keeps that
awkward to exploit; it does not make it false.

`storage.googleapis.com` deserves its own thought. It is a general-purpose read
*and* write endpoint for any bucket on the internet, not only those you hold
credentials for — the widest single line in the allowlist, in a sandbox whose
stated job is limiting exfiltration. It is the first entry to cut if the data
can be reached another way.

`sts` and `iamcredentials` are deliberately absent: they are only needed to
exchange or impersonate *inside* the container, which the credential approach
below avoids. `accounts.google.com` is absent too — it is only needed for an
interactive `gcloud auth login`.

**Credentials** are the other half, and they are handled by not putting one in
here at all.

`gcp-metadata-broker.py` speaks the same protocol as the metadata server a GCE
VM exposes on 169.254.169.254. Every Google client — `gcloud`, Python, Go, Java
— knows how to get credentials that way, and all of them honour
`GCE_METADATA_HOST` to be pointed elsewhere. `devcontainer.json` points them at
the broker. The sandbox then authenticates like a VM without holding a
credential at all.

It runs in **its own container**, started by `run-gcp-broker.sh`. That is the
arrangement the rest of this file argues for, applied to credentials:

| | holds |
|---|---|
| broker container | the Google credential, and gcloud. No repos. |
| sandbox | the repos. No credential — only short-lived tokens. |
| host | neither. |

Both containers share a user-defined Docker network so the sandbox can reach the
broker by name. It has to be user-defined: Docker runs its embedded DNS resolver
only on those, so the names would not resolve on the default bridge. No port is
published, so the broker is reachable from that network and nowhere else.

The broker answers as **`metadata.google.internal` on port 80** — a network
alias, and exactly what a real GCE metadata server is — so clients with that
name baked in find it rather than failing. But `GCE_METADATA_IP` in
`devcontainer.json` is still what makes any client *try*: detection works by
pinging that address, and its default is the real link-local `169.254.169.254`,
which nothing here answers. Leave it unset and you get "no credentialed
accounts" even with a broker running and perfectly reachable.

```bash
./run-gcp-broker.sh up        # start it
./run-gcp-broker.sh login     # authenticate it, once — see below
./run-gcp-broker.sh check     # can a peer container reach it?
```

Then rebuild the sandbox and `gcloud` works inside it with no login step.

### Verifying it works

The two commands answer different questions, and the difference matters when
something is broken:

- `status` asks the broker about itself, over its own loopback. It proves the
  process runs and knows who it is. It proves nothing about reachability.
- `check` runs a throwaway container on the same network — the sandbox's exact
  position — and walks the chain: DNS resolves the name, the port answers, the
  `Metadata-Flavor` header is enforced, a token comes back. When wiring is
  wrong, this is the one that says so, and which link failed.

From inside the sandbox, the end-to-end check is just:

```bash
gcloud auth list                 # the broker's identity, no login here
gcloud auth print-access-token   # a token, fetched over the network
```

And to watch the traffic itself, `./run-gcp-broker.sh logs` prints a line per
request with the caller's address. Note that a *cached* token is served without
a `minted` line — the request line is what tells you the sandbox is talking to
the broker at all, which is why it logs every request rather than only mints.

### Using it from another container

Nothing about the broker is specific to this sandbox. Any container gets
credentials by joining the network and being pointed at it — three lines in
another project's `devcontainer.json`, and no credential or login on that side:

```jsonc
"runArgs": ["--network=diogenes-gcp"],
"containerEnv": {
  "GCE_METADATA_HOST": "metadata.google.internal",
  "GCE_METADATA_IP": "metadata.google.internal"
},
"initializeCommand": "docker network inspect diogenes-gcp >/dev/null 2>&1 || docker network create diogenes-gcp >/dev/null"
```

Or for a plain container:

```bash
docker run --network diogenes-gcp \
  -e GCE_METADATA_HOST=metadata.google.internal \
  -e GCE_METADATA_IP=metadata.google.internal \
  my-image
```

**Understand what joining the network means.** The broker has no per-caller
authentication — it answers anything that can reach it, and `Metadata-Flavor`
is a header any client sends, not a secret. So *network membership is the
authorization boundary*, and attaching a container to `diogenes-gcp` grants it
the broker's full identity. That is the reason to point `BROKER_SA` at a
read-only account rather than run it as yourself: the blast radius of the
network is the blast radius of that identity.

Which also means: do not attach a container running code you do not trust, on
the assumption that the sandbox's own firewall protects anything. It does not
apply to other containers.

If different projects should have *different* access, run a broker per project
rather than sharing one. Every name is overridable:

```bash
NETWORK=gcp-projectb NAME=gcp-broker-b VOLUME=gcp-broker-b-config \
BROKER_SA=reader@project-b.iam.gserviceaccount.com BROKER_PROJECT=project-b \
./run-gcp-broker.sh up
```

That project's container then joins `gcp-projectb` and points at
`metadata.google.internal` as usual — each network has its own broker answering
to that alias, so the client config is identical and only the network differs.
Separate networks, separate identities, no shared blast radius.

`login` runs `gcloud auth login --no-launch-browser` in the broker container.
There is no browser in there, so it prints a URL: open it wherever you do have
one, approve, and the browser will then fail to load a `localhost` address —
**that failure is expected**. Copy the whole failed URL out of the address bar
and paste it back at the prompt. It carries the `code` and `state` the flow
needs. Pasting only the code fails, and so does losing the quotes around a URL
containing `&`.

The credential lives in the `gcp-broker-config` volume, so it survives restarts;
`docker volume rm gcp-broker-config` is how you revoke it locally.

Run with `BROKER_SA` unset, the broker hands out whatever account you logged it
in as — which is usually far more access than the sandbox needs. Set it to a
scoped identity instead:

```bash
BROKER_SA=sandbox-reader@my-project.iam.gserviceaccount.com \
BROKER_PROJECT=my-project \
./run-gcp-broker.sh up
```

`create-reader-service-account.sh` makes that identity. It creates **no key** —
access is by impersonation, so the account has nothing to steal — and grants at
the narrowest scope each role supports: per bucket, per Artifact Registry
repository, project-level only for Cloud Run and Logging.

```bash
# needs a gcloud; run it inside the broker container if the host has none:
#   docker cp create-reader-service-account.sh gcp-broker:/tmp/
#   docker exec -it gcp-broker env PROJECT=... bash /tmp/create-reader-service-account.sh
PROJECT=my-project \
BUCKETS="my-source my-lake" \
./create-reader-service-account.sh          # DRY_RUN=1 to see the commands first
```

Then, inside:

```bash
gcloud auth list          # the broker's identity, with no login step
```

Why this rather than a key file in `agent-sandbox-home`:

- **Nothing durable is inside.** Only access tokens cross, and they expire on
  their own. A key in the home volume is long-lived and sits in the same
  container as whatever untrusted repo you cloned.
- **No hourly re-auth.** Clients fetch a token when they need one, so a long
  session refreshes transparently instead of dying at the hour mark. This is the
  reason to prefer it over passing `CLOUDSDK_AUTH_ACCESS_TOKEN` by hand.
- **Client libraries work too**, not just the CLI. `CLOUDSDK_AUTH_ACCESS_TOKEN`
  is read by `gcloud` alone; metadata credentials are what `google-auth` and its
  equivalents look for natively.
- **Revocation is Ctrl-C.** Stop the process and access ends with the last
  token, leaving no key behind to find and delete.

The honest limits. Anything that can reach the broker's port can get a token, so
the identity it impersonates is the real boundary — keep it read-only. It
listens on `0.0.0.0` by default and says so loudly at startup; set `BROKER_BIND`
to the container gateway, or firewall the port, on any machine you do not
control the network of. `init-firewall.sh` allows exactly one port to the host
gateway for this and nothing else, so the container cannot otherwise reach the
host. And with `BROKER_SA` unset it hands out *your own* credentials, which is
almost always more access than the container should have — it warns about that
too.

## Adapting per project

The base image is deliberately thin (Python 3.12 + Node 22, plus the Google
Cloud CLI — see below). For a heavier stack, add
[Dev Container Features](https://containers.dev/features) to
`devcontainer.json` rather than editing the Dockerfile:

```jsonc
"features": {
  "ghcr.io/devcontainers/features/go:1": { "version": "1.23" },
  "ghcr.io/devcontainers/features/rust:1": {}
}
```

Do **not** add the `docker-in-docker` feature. It reintroduces exactly the
escape vector this setup exists to close.
