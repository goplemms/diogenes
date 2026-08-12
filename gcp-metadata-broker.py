#!/usr/bin/env python3
"""A GCE metadata server, running on the host, for containers that should not
hold a credential.

Every Google client library — gcloud, Python, Go, Java — knows how to get
credentials from the metadata server a GCE VM exposes on 169.254.169.254, and
all of them honour GCE_METADATA_HOST to be pointed somewhere else. So: run this
somewhere the sandbox can reach but cannot read, point the sandbox at it, and
the container authenticates like a VM without ever holding a key.

Normally that somewhere is a container of its own — see run-gcp-broker.sh, which
is how this is meant to be started. It could run on a host instead, but this
project's premise is that tooling lives in containers and the host stays clean,
and a broker on the host needs gcloud installed there.

What that buys, over putting a service-account key in the container:

  - Nothing durable is inside. Only access tokens cross the boundary, and they
    die on their own in an hour. The key, or your own login, stays out here.
  - No expiry to manage by hand. Clients ask for a token when they need one, so
    a long session refreshes transparently instead of dying at the hour mark.
  - Client libraries work, not just gcloud. CLOUDSDK_AUTH_ACCESS_TOKEN is read
    by the CLI alone; metadata credentials are what google-auth and friends look
    for natively.
  - Revocation is a Ctrl-C. Stop this process and the container's access ends
    with the last token's lifetime, with no key left behind to hunt down.

Be clear about what it does not buy. Anything that can reach this port can get a
token, and that token carries whatever the underlying identity carries. This
moves the credential out of reach of a container; it does not make the container
untrusted-safe. Scope the identity to read-only and treat the port as sensitive.

Usage:

    BROKER_SA=reader@my-project.iam.gserviceaccount.com \\
    BROKER_PROJECT=my-project \\
    ./run-gcp-broker.sh up
    ./run-gcp-broker.sh login          # once, to authenticate it

Requires a gcloud wherever this runs, already logged in — which the broker image
provides and `login` sets up. With BROKER_SA set it impersonates that account,
which needs roles/iam.serviceAccountTokenCreator and mints no key; without it,
it hands out the broker's own user token, which is almost always more access
than the sandbox should have.
"""

import json
import os
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SA = os.environ.get("BROKER_SA", "")
PROJECT = os.environ.get("BROKER_PROJECT", "")
PORT = int(os.environ.get("BROKER_PORT", "8080"))
BIND = os.environ.get("BROKER_BIND", "0.0.0.0")

# How long a minted token is treated as good for. gcloud does not tell us when
# the token it printed actually expires, so this is deliberately short of the
# real hour: clients are handed the remaining time and come back before the
# token dies rather than after.
TTL = int(os.environ.get("BROKER_TTL", "2700"))

SCOPES = ["https://www.googleapis.com/auth/cloud-platform"]

_lock = threading.Lock()
_cached = {"token": None, "minted": 0.0}


def log(msg):
    print(f"broker: {msg}", file=sys.stderr, flush=True)


def mint():
    """Return (token, seconds_remaining), minting a new one only when needed."""
    with _lock:
        age = time.time() - _cached["minted"]
        if _cached["token"] and age < TTL:
            return _cached["token"], int(TTL - age)

        cmd = ["gcloud", "auth", "print-access-token"]
        if SA:
            cmd.append(f"--impersonate-service-account={SA}")
        try:
            out = subprocess.run(
                cmd, capture_output=True, text=True, timeout=30, check=True
            )
        except subprocess.CalledProcessError as e:
            # gcloud puts the useful part on stderr; without it the container
            # just sees a 500 and you are guessing.
            raise RuntimeError((e.stderr or "").strip() or "gcloud failed") from e
        except FileNotFoundError as e:
            raise RuntimeError("gcloud is not on PATH on this host") from e

        token = out.stdout.strip()
        if not token:
            raise RuntimeError("gcloud returned an empty token")
        _cached["token"] = token
        _cached["minted"] = time.time()
        log(f"minted a token for {SA or 'your own account'}")
        return token, TTL


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass  # too chatty; we log the things that matter ourselves

    def _send(self, code, body=b"", ctype="text/plain"):
        # One line per request, always on. This is the only place you can watch
        # the sandbox actually talking to the broker: mint() logs when a token is
        # minted, but a cached token produces no line there, so without this a
        # working setup looks identical to a silent one.
        #
        # It doubles as the audit trail. "Which address asked for a token, and
        # when" is exactly the question worth being able to answer about a thing
        # that hands out credentials.
        log(f"{self.client_address[0]} {self.command} {self.path.split('?')[0]} -> {code}")
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        # The real metadata server sets this on every response, and clients
        # check for it to decide they are talking to the genuine article.
        self.send_header("Metadata-Flavor", "Google")
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        # The real server refuses requests without this header, which is what
        # stops a browser on the host being talked into fetching a token by a
        # hostile page. Keep the same rule.
        if self.headers.get("Metadata-Flavor") != "Google":
            self._send(403, "Metadata-Flavor: Google header required\n")
            return

        path = self.path.split("?")[0]
        recursive = "recursive=true" in self.path

        if path in ("/", "/computeMetadata/v1/", "/computeMetadata/v1"):
            self._send(200, "ok\n")
            return

        base = "/computeMetadata/v1/instance/service-accounts"

        if path in (f"{base}/", f"{base}/default/"):
            if recursive:
                try:
                    token, ttl = mint()
                except RuntimeError as e:
                    log(f"ERROR {e}")
                    self._send(500, f"{e}\n")
                    return
                self._send(
                    200,
                    json.dumps(
                        {
                            "aliases": ["default"],
                            "email": SA or "default",
                            "scopes": SCOPES,
                            "token": {
                                "access_token": token,
                                "expires_in": ttl,
                                "token_type": "Bearer",
                            },
                        }
                    ),
                    "application/json",
                )
            else:
                self._send(200, "default/\n")
            return

        if path == f"{base}/default/token":
            try:
                token, ttl = mint()
            except RuntimeError as e:
                log(f"ERROR {e}")
                self._send(500, f"{e}\n")
                return
            self._send(
                200,
                json.dumps(
                    {
                        "access_token": token,
                        "expires_in": ttl,
                        "token_type": "Bearer",
                    }
                ),
                "application/json",
            )
            return

        if path == f"{base}/default/email":
            self._send(200, SA or "default")
            return

        if path == f"{base}/default/scopes":
            self._send(200, "\n".join(SCOPES) + "\n")
            return

        if path == "/computeMetadata/v1/project/project-id":
            self._send(200, PROJECT or "unset")
            return

        self._send(404, "not found\n")


def main():
    if not PROJECT:
        log("WARNING BROKER_PROJECT is unset; project-id will report 'unset'")
    if not SA:
        log("WARNING BROKER_SA is unset — handing out YOUR user credentials.")
        log("WARNING That is almost certainly more access than the container needs.")

    # Reaching this port is equivalent to holding the credential, so where it
    # listens matters. Run under run-gcp-broker.sh this is a container with no
    # published port, so 0.0.0.0 means the Docker network and nothing else, and
    # a warning here would be noise — the kind that teaches people to skim past
    # warnings that do matter.
    #
    # Run directly on a host it is a different story, and there the warning is
    # the point. IN_CONTAINER is set by run-gcp-broker.sh; absent it, assume the
    # exposed case and say so.
    if BIND == "0.0.0.0" and not os.environ.get("BROKER_IN_CONTAINER"):
        log(f"WARNING listening on all interfaces:{PORT} — anything that can")
        log("WARNING route here can mint tokens. Set BROKER_BIND to narrow it,")
        log("WARNING or run it via run-gcp-broker.sh, which does not publish a port.")

    log(f"serving metadata on {BIND}:{PORT} for {SA or 'your own account'}")
    ThreadingHTTPServer((BIND, PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
