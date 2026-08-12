#!/usr/bin/env bash
# Create a read-only service account for gcp-metadata-broker.py to impersonate.
#
# The point of the broker is that no credential lives in the container. This
# script keeps the other half of that bargain: it creates NO KEY. Access happens
# by impersonation, which is why it grants you serviceAccountTokenCreator on the
# account at the end. If anyone later runs
#
#     gcloud iam service-accounts keys create ...
#
# against this account, that undoes the design — there is suddenly a long-lived
# file that can be copied, and stopping the broker stops revoking anything.
#
# Everything is granted at the narrowest scope the role supports: buckets are
# bound per bucket and Artifact Registry per repository, rather than handing out
# project-wide storage or registry read. Cloud Run and Logging are project-level
# because that is the useful granularity for reading job status and job output.
#
# Bindings are additive. Running this twice is harmless; it never removes a
# grant, and it never narrows one that is already wider.
#
# Usage:
#
#   PROJECT=my-project \
#   BUCKETS="my-source my-lake" \
#   AR_REPOS="my-images" AR_LOCATION=us-central1 \
#   ./create-reader-service-account.sh
#
#   DRY_RUN=1 ... ./create-reader-service-account.sh    # print, do not execute

set -euo pipefail

PROJECT="${PROJECT:?set PROJECT to the target project id}"
SA_NAME="${SA_NAME:-sandbox-reader}"
SA_DESC="${SA_DESC:-Read-only identity for the diogenes sandbox metadata broker}"

# Space-separated bucket names, without the gs:// prefix. Optional.
BUCKETS="${BUCKETS:-}"
# Space-separated Artifact Registry repository names, plus their location.
AR_REPOS="${AR_REPOS:-}"
AR_LOCATION="${AR_LOCATION:-}"

# Who will be allowed to impersonate. Defaults to whoever gcloud is logged in as
# — that is the account the broker shells out from.
CALLER="${CALLER:-$(gcloud config get-value account 2>/dev/null)}"

SA_EMAIL="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"
MEMBER="serviceAccount:${SA_EMAIL}"

# Suppression lives here rather than at the call sites. Redirecting each caller
# to /dev/null would swallow the dry-run print as well, which quietly turns
# DRY_RUN into a list of section headings and no commands. stderr is left alone
# so failures still surface.
run() {
  if [ -n "${DRY_RUN:-}" ]; then
    printf '  '; printf '%q ' "$@"; printf '\n'
  else
    "$@" >/dev/null
  fi
}

[ -n "$CALLER" ] || { echo "no CALLER and gcloud has no active account" >&2; exit 1; }

echo "project        : $PROJECT"
echo "service account: $SA_EMAIL"
echo "impersonated by: $CALLER"
echo "buckets        : ${BUCKETS:-<none>}"
echo "AR repos       : ${AR_REPOS:-<none>}${AR_LOCATION:+ in $AR_LOCATION}"
echo

# --- the account itself -----------------------------------------------------
# Tolerate re-runs: a 409 from an account that already exists is not a failure
# worth aborting on, and the bindings below still need applying.
echo "==> service account"
if gcloud iam service-accounts describe "$SA_EMAIL" --project="$PROJECT" >/dev/null 2>&1; then
  echo "  exists already, leaving it alone"
else
  run gcloud iam service-accounts create "$SA_NAME" \
    --project="$PROJECT" \
    --display-name="diogenes sandbox reader" \
    --description="$SA_DESC"
fi

# --- project-level reads ----------------------------------------------------
# run.viewer covers Cloud Run services, jobs and executions.
#
# logging.viewer is the narrow one on purpose: it deliberately excludes Data
# Access audit logs, which need roles/logging.privateLogViewer. Reading job
# output does not require those, so it does not ask for them.
#
# --condition=None is not decoration. Without it the command prompts for a
# condition when the policy already carries one, which hangs a script.
echo "==> project roles"
for role in roles/run.viewer roles/logging.viewer; do
  echo "  $role"
  run gcloud projects add-iam-policy-binding "$PROJECT" \
    --member="$MEMBER" --role="$role" --condition=None
done

# --- per-bucket reads -------------------------------------------------------
# objectViewer carries objects.get and objects.list, which is what answering
# "is this file in the bucket" needs. It does NOT grant buckets.list, so the
# account cannot enumerate the project's other buckets — bind each one you
# actually want readable.
echo "==> bucket roles"
if [ -z "$BUCKETS" ]; then
  echo "  none requested"
else
  for b in $BUCKETS; do
    echo "  gs://$b -> roles/storage.objectViewer"
    run gcloud storage buckets add-iam-policy-binding "gs://$b" \
      --member="$MEMBER" --role=roles/storage.objectViewer
  done
fi

# --- per-repository image reads ---------------------------------------------
echo "==> artifact registry roles"
if [ -z "$AR_REPOS" ]; then
  echo "  none requested"
elif [ -z "$AR_LOCATION" ]; then
  echo "  AR_REPOS set but AR_LOCATION is empty — skipping" >&2
else
  for r in $AR_REPOS; do
    echo "  $r -> roles/artifactregistry.reader"
    run gcloud artifacts repositories add-iam-policy-binding "$r" \
      --location="$AR_LOCATION" --project="$PROJECT" \
      --member="$MEMBER" --role=roles/artifactregistry.reader
  done
fi

# --- impersonation, in place of a key ---------------------------------------
echo "==> impersonation"
echo "  $CALLER -> roles/iam.serviceAccountTokenCreator"
run gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT" \
  --member="user:${CALLER}" \
  --role=roles/iam.serviceAccountTokenCreator

echo
if [ -n "${DRY_RUN:-}" ]; then
  echo "dry run — nothing was changed"
  exit 0
fi

# IAM changes are eventually consistent; a token minted a second after the
# binding lands can still fail. Worth one retry before reporting a problem.
echo "==> verifying impersonation"
for attempt in 1 2 3; do
  if gcloud auth print-access-token --impersonate-service-account="$SA_EMAIL" >/dev/null 2>&1; then
    echo "  ok — token minted, no key created"
    echo
    echo "start the broker with:"
    echo "  BROKER_SA=$SA_EMAIL BROKER_PROJECT=$PROJECT ./gcp-metadata-broker.py"
    exit 0
  fi
  echo "  attempt $attempt failed; IAM may still be propagating"
  sleep 5
done

echo "  could not mint a token after 3 attempts." >&2
echo "  check that $CALLER has roles/iam.serviceAccountTokenCreator on $SA_EMAIL," >&2
echo "  and that the IAM Service Account Credentials API is enabled." >&2
exit 1
