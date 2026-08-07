#!/usr/bin/env bash
# Rootless Docker install for Ubuntu 24.04 (Noble).
#
# Installs from Docker's apt repo *deliberately* — the docker-ce-rootless-extras
# deb ships the AppArmor profile for rootlesskit that Ubuntu 24.04 requires
# (kernel.apparmor_restrict_unprivileged_userns=1 is enabled on this machine).
# The get.docker.com rootless script installs to ~/bin, a non-standard path the
# bundled profile does not cover, and then fails.
#
# Run from the repo root, on the host:  bash install-rootless-docker.sh
set -euo pipefail

# --- Refuse to run anywhere but a host machine -------------------------------
# This script installs a Docker daemon. Running it inside the sandbox would be
# docker-in-docker: the exact escape vector the harness exists to close. That
# mistake used to be impossible because this file lived outside the folder you
# open in the container; now that it sits at the repo root, it is one
# tab-complete away from any shell inside /workspace.
#
# /.dockerenv is the signal that actually fires. The cgroup grep below is kept
# as a fallback for other runtimes, but do not rely on it: under cgroup v2 the
# container's /proc/1/cgroup is namespaced to "0::/", so it silently matches
# nothing. Verified against this project's own container.
if [ -e /.dockerenv ] || [ -e /run/.containerenv ] \
   || [ -n "${REMOTE_CONTAINERS:-}" ] || [ -n "${CODESPACES:-}" ] \
   || grep -qE '(docker|containerd|libpod)' /proc/1/cgroup 2>/dev/null; then
  echo "install-rootless-docker: refusing to run — this looks like a container." >&2
  echo "  Installing Docker in here would be docker-in-docker and would void the" >&2
  echo "  sandbox. Run this on the host machine instead." >&2
  exit 1
fi

# --- Ubuntu only -------------------------------------------------------------
# The header's reasoning — that docker-ce-rootless-extras ships the AppArmor
# profile Ubuntu's userns restriction requires — is Ubuntu-specific. Fail up
# front rather than half-installing on a distro this was never tested against.
# shellcheck source=/dev/null
. /etc/os-release 2>/dev/null || true
if [ "${ID:-}" != "ubuntu" ]; then
  echo "install-rootless-docker: refusing to run — written and tested for Ubuntu" >&2
  echo "  (found ID=${ID:-unknown}). The rootless setup differs meaningfully per" >&2
  echo "  distro; adapt it deliberately rather than letting apt-get fail midway." >&2
  exit 1
fi
if [ "${VERSION_ID:-}" != "24.04" ]; then
  echo "install-rootless-docker: WARNING tested on Ubuntu 24.04, found ${VERSION_ID:-unknown}." >&2
  echo "  Continuing in 5s — Ctrl-C to abort." >&2
  sleep 5
fi

echo "==> [1/5] Docker apt repository"
sudo apt-get update
sudo apt-get install -y ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

echo "==> [2/5] Packages (engine + rootless extras + userns tooling)"
sudo apt-get update
sudo apt-get install -y \
  docker-ce docker-ce-cli containerd.io \
  docker-buildx-plugin docker-compose-plugin \
  docker-ce-rootless-extras uidmap slirp4netns

echo "==> [3/5] Disabling the rootful daemon"
# Installing docker-ce starts a system-wide rootful daemon and creates the
# 'docker' group. Both are exactly what we are trying to avoid: group membership
# is root-equivalent, and a reachable rootful socket is a one-command host
# takeover. The dockerd binary is still needed — only the system service is off.
sudo systemctl disable --now docker.service docker.socket || true

# Verify rather than trust. The `|| true` above is there because the units may
# legitimately not exist on a re-run — but if they exist and are still running
# after that command, every guarantee this script sets up is void, and silently
# so. A live rootful socket is a one-command host takeover, which is precisely
# the thing being removed here. Refuse to continue in that state.
for unit in docker.service docker.socket; do
  if systemctl is-active --quiet "$unit"; then
    echo "install-rootless-docker: FATAL — $unit is still active after disable." >&2
    echo "  Refusing to continue: a running rootful daemon defeats the entire" >&2
    echo "  point of this setup. Investigate before re-running." >&2
    exit 1
  fi
done
echo "    rootful daemon confirmed inactive"

echo "==> [4/5] Keeping containers alive after logout"
sudo loginctl enable-linger "$USER"

echo "==> [5/5] Per-user rootless daemon"
dockerd-rootless-setuptool.sh install
systemctl --user enable --now docker

# Make every client — shell and GUI-launched VS Code alike — find the rootless
# socket. The context is what VS Code honours (it shells out to `docker`);
# DOCKER_HOST covers plain shells. Both are set so they cannot disagree.
docker context use rootless
if ! grep -q 'DOCKER_HOST=unix:///run/user' "$HOME/.bashrc" 2>/dev/null; then
  {
    echo ''
    echo '# rootless Docker'
    echo "export DOCKER_HOST=unix://${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/docker.sock"
  } >> "$HOME/.bashrc"
fi

echo
echo "==> Done. Verify with:"
echo "    docker info --format '{{.SecurityOptions}}'   # expect: rootless"
echo "    id -u; docker run --rm alpine id -u           # expect: 1000 then 0"
