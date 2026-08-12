#!/usr/bin/env bash
# Run the metadata broker in its own container.
#
# The broker used to assume a gcloud on the host. That is the wrong shape for
# this project: the whole point is that tooling lives in containers and the host
# stays clean. So the credential moves into a container of its own instead —
# neither on the host, nor in the sandbox where untrusted repos are cloned.
#
# Three containers' worth of separation, for what it is worth:
#
#   this one      holds the Google credential, has gcloud, no repos
#   the sandbox   has the repos, no credential, gets short-lived tokens
#   the host      has neither
#
# Both containers sit on a user-defined Docker network so the sandbox can reach
# the broker by name. That is why the network is user-defined rather than the
# default bridge: Docker only runs its embedded DNS resolver on user-defined
# networks, so `gcp-broker` would not resolve on the default one.
#
# Usage:
#
#   ./run-gcp-broker.sh up        # start it (creates network and volume)
#   ./run-gcp-broker.sh login     # authenticate it, once
#   ./run-gcp-broker.sh status    # is it answering, and as whom?
#   ./run-gcp-broker.sh check     # can a peer container reach it? (end to end)
#   ./run-gcp-broker.sh logs
#   ./run-gcp-broker.sh down

set -euo pipefail

NETWORK="${NETWORK:-diogenes-gcp}"
NAME="${NAME:-gcp-broker}"
VOLUME="${VOLUME:-gcp-broker-config}"
# Port 80, not 8080, and aliased as metadata.google.internal below — because
# that pair is what a real GCE metadata server is, and every Google client
# defaults to exactly it. google-auth's built-in default is literally
# 'metadata.google.internal' with no port.
#
# The earlier gcp-broker:8080 arrangement only worked for clients that read
# GCE_METADATA_HOST. Anything with the name baked in — parts of gcloud, other
# language SDKs — looked for the real address, found nothing, and reported no
# credentials at all.
#
# This does NOT make the env vars optional, which is worth being exact about.
# Clients decide whether they are on GCE by pinging GCE_METADATA_IP, and its
# default is the real link-local 169.254.169.254, which nothing here answers.
# Leave that unset and detection fails before the name is ever used. Matching
# the real name and port widens which clients work; GCE_METADATA_IP is still
# what makes any of them try.
#
# Binding 80 needs root, which is what this container runs as. That is fine
# here: it holds one script and no repos.
PORT="${BROKER_PORT:-80}"

# Google's own image, so gcloud is not something this repo has to build and keep
# current. :slim carries gcloud and a Python, which is all the broker needs.
IMAGE="${IMAGE:-gcr.io/google.com/cloudsdktool/google-cloud-cli:slim}"

BROKER_SA="${BROKER_SA:-}"
BROKER_PROJECT="${BROKER_PROJECT:-}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/gcp-metadata-broker.py"

die() { echo "run-gcp-broker: $*" >&2; exit 1; }

[ -f "$SCRIPT" ] || die "cannot find gcp-metadata-broker.py next to this script"
command -v docker >/dev/null || die "docker is not on PATH"

ensure_network() {
  # Idempotent: `network create` on an existing network is an error, not a
  # no-op, so the existence check has to come first.
  docker network inspect "$NETWORK" >/dev/null 2>&1 || {
    echo "creating network $NETWORK"
    docker network create "$NETWORK" >/dev/null
  }
}

case "${1:-up}" in

up)
  ensure_network
  docker volume inspect "$VOLUME" >/dev/null 2>&1 || {
    echo "creating volume $VOLUME (this is where the credential will live)"
    docker volume create "$VOLUME" >/dev/null
  }
  docker rm -f "$NAME" >/dev/null 2>&1 || true

  # The script is mounted read-only rather than baked into an image, so editing
  # it is a restart rather than a rebuild. A bind mount is fine here in a way it
  # would not be for the sandbox: this container runs one file we wrote, with no
  # untrusted repo anywhere near it.
  #
  # No port is published. The sandbox reaches this over the Docker network by
  # name; publishing would put a token endpoint on the host's interfaces, which
  # is the exposure the standalone broker had to warn about.
  # The alias is what makes this work for clients that never look at
  # GCE_METADATA_HOST: on this network, metadata.google.internal resolves here,
  # so a hardcoded lookup finds the broker instead of failing.
  docker run -d \
    --name "$NAME" \
    --network "$NETWORK" \
    --network-alias metadata.google.internal \
    --restart unless-stopped \
    -v "$VOLUME:/root/.config/gcloud" \
    -v "$SCRIPT:/broker.py:ro" \
    -e "BROKER_SA=$BROKER_SA" \
    -e "BROKER_PROJECT=$BROKER_PROJECT" \
    -e "BROKER_PORT=$PORT" \
    -e "BROKER_IN_CONTAINER=1" \
    "$IMAGE" python3 /broker.py >/dev/null

  echo "broker up as '$NAME' on network '$NETWORK', port $PORT"
  if ! docker exec "$NAME" gcloud auth list --filter=status:ACTIVE \
        --format='value(account)' 2>/dev/null | grep -q .; then
    echo
    echo "It has no credential yet. Authenticate it with:"
    echo "    $0 login"
  fi
  ;;

login)
  docker inspect "$NAME" >/dev/null 2>&1 || die "not running; try '$0 up' first"
  echo "Authenticating the broker container."
  echo
  echo "There is no browser in here, so gcloud will print a URL. Open it on"
  echo "whatever machine has a browser, approve, and the browser will then fail"
  echo "to load a localhost address — that failure is expected. Copy that whole"
  echo "failed URL out of the address bar and paste it back at the prompt."
  echo
  docker exec -it "$NAME" gcloud auth login --no-launch-browser
  echo
  echo "Now active:"
  docker exec "$NAME" gcloud auth list --filter=status:ACTIVE --format='value(account)'
  echo "Restarting so the broker picks it up..."
  docker restart "$NAME" >/dev/null
  ;;

status)
  docker inspect "$NAME" >/dev/null 2>&1 || die "not running"
  echo -n "container : "; docker inspect -f '{{.State.Status}}' "$NAME"
  echo -n "account   : "
  docker exec "$NAME" gcloud auth list --filter=status:ACTIVE \
    --format='value(account)' 2>/dev/null || echo "(none)"
  echo "token     :"
  # Asked from inside the container, because nothing is published to the host.
  docker exec "$NAME" python3 -c "
import json,urllib.request
r=urllib.request.Request('http://127.0.0.1:$PORT/computeMetadata/v1/instance/service-accounts/default/token',
                         headers={'Metadata-Flavor':'Google'})
try:
    d=json.load(urllib.request.urlopen(r,timeout=20))
    print('  ok, expires in', d['expires_in'], 's')
except Exception as e:
    print('  FAILED:', e)
"
  ;;

check)
  # `status` asks the broker about itself over its own loopback, which proves
  # the process works and nothing about whether anyone can reach it. This runs
  # a throwaway container on the same network — the sandbox's exact position —
  # so it exercises the parts that actually break: does the network exist, does
  # Docker's DNS resolve the name, is the port open, does the handshake pass.
  ensure_network
  docker run --rm --network "$NETWORK" "$IMAGE" python3 -c "
import json, socket, urllib.request, sys
# Probe the alias, not the container name: metadata.google.internal is the name
# real clients use, so this tests the path that actually matters.
host, port = 'metadata.google.internal', $PORT
for name in ('$NAME', host):
    try:
        print('  DNS      : %s -> %s' % (name, socket.gethostbyname(name)))
    except Exception as e:
        print('  DNS      : FAILED for %s (%s)' % (name, e))
        print('             is this container on network $NETWORK? is the broker up?')
        sys.exit(1)

def get(path, hdr=True):
    r = urllib.request.Request('http://%s:%d%s' % (host, port, path),
                               headers={'Metadata-Flavor': 'Google'} if hdr else {})
    return urllib.request.urlopen(r, timeout=20)

try:
    get('/')
    print('  reachable: yes, and it answered the ping')
except Exception as e:
    print('  reachable: FAILED (%s) — broker up? right port?' % e); sys.exit(1)

# A request without the header must be refused. If this succeeds, something
# other than the broker is answering on that port.
try:
    get('/', hdr=False); print('  header   : NOT enforced — is this really the broker?')
except urllib.error.HTTPError as e:
    print('  header   : enforced (%s without Metadata-Flavor)' % e.code)

try:
    d = json.load(get('/computeMetadata/v1/instance/service-accounts/default/token'))
    print('  token    : ok, expires in %ss' % d['expires_in'])
except Exception as e:
    print('  token    : FAILED (%s) — has it been logged in? try \'login\'' % e); sys.exit(1)
print()
print('  messages are flowing; watch them live with: $0 logs')
"
  ;;

logs) docker logs -f "$NAME" ;;

down)
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  echo "stopped. The credential survives in volume '$VOLUME'."
  echo "To destroy it too: docker volume rm $VOLUME"
  ;;

*) die "unknown command '${1}' — try up, login, status, check, logs, down" ;;
esac
