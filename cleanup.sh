#!/usr/bin/env bash
# Targeted cleanup for resources created by deploy.yml.
# Run from Google Cloud Shell or a machine with gcloud and jq installed.
#

#1: export PROJECT_ID="project_id"
#   gcloud config set project $PROJECT_ID


#run this after uploading the file in console
: '
chmod +x cleanup.sh
./cleanup.sh
'




# Safety choices:
# - Never deletes the GCP project or disables APIs.
# - Shows a preview and requires an exact confirmation phrase.
# - Preserves GOOGLE_API_KEY by default (it may be shared).
# - Does not remove project-wide IAM bindings.
# - Reports failures instead of silently treating them as success.

set -Eeuo pipefail

REGION="us-central1"
SERVICE_NAME="meridian-ai-cloud-run"
INDEX_DISPLAY_NAME="financial-docs-production"
ENDPOINT_DISPLAY_NAME="financial-docs-endpoint"
SECRET_NAME="GOOGLE_API_KEY"
IMAGE="gcr.io/PROJECT_PLACEHOLDER/meridian-ai-cloud-run"

FAILURES=()
WARNINGS=()

say() { printf '\n%s\n' "$*"; }
warn() { WARNINGS+=("$*"); printf 'WARNING: %s\n' "$*" >&2; }
fail() { FAILURES+=("$*"); printf 'ERROR: %s\n' "$*" >&2; }

need_command() {
  command -v "$1" >/dev/null 2>&1 || {
    printf 'Required command not found: %s\n' "$1" >&2
    exit 1
  }
}

need_command gcloud
need_command jq

say "=== Meridian AI GCP cleanup ==="
read -r -p "Enter the exact GCP Project ID: " PROJECT_ID
if [[ -z "${PROJECT_ID//[[:space:]]/}" ]]; then
  echo "Project ID cannot be empty." >&2
  exit 1
fi

# Basic format guard; this is not a substitute for verifying the project in Console.
if [[ ! "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; then
  echo "That does not look like a valid GCP project ID. Stopping." >&2
  exit 1
fi

BUCKET="${PROJECT_ID}-vector-staging"
IMAGE="gcr.io/${PROJECT_ID}/meridian-ai-cloud-run"

gcloud config set project "$PROJECT_ID" >/dev/null
ACTIVE_PROJECT="$(gcloud config get-value project 2>/dev/null)"
if [[ "$ACTIVE_PROJECT" != "$PROJECT_ID" ]]; then
  echo "Active project mismatch. Expected $PROJECT_ID, got $ACTIVE_PROJECT. Stopping." >&2
  exit 1
fi

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"
if [[ -z "$PROJECT_NUMBER" ]]; then
  echo "Could not verify access to project $PROJECT_ID. Stopping." >&2
  exit 1
fi

say "Verified project: $PROJECT_ID (project number $PROJECT_NUMBER)"
say "This script will target only the following named resources:"
printf '  - Cloud Run service: %s (%s)\n' "$SERVICE_NAME" "$REGION"
printf '  - Vertex AI index: display name %s (%s)\n' "$INDEX_DISPLAY_NAME" "$REGION"
printf '  - Vertex AI endpoint: display name %s (%s)\n' "$ENDPOINT_DISPLAY_NAME" "$REGION"
printf '  - Cloud Storage bucket: gs://%s\n' "$BUCKET"
printf '  - Container image: %s\n' "$IMAGE"
printf '  - Secret Manager secret: %s (preserved by default)\n' "$SECRET_NAME"
say "It will NOT delete the project, disable APIs, remove IAM bindings, or bulk-delete Cloud Build logs."

# Optional deletion of the secret. It is safer to preserve it unless you know it is exclusive
# to this application. Set DELETE_SECRET=true below only after checking its consumers.
DELETE_SECRET=false

say "Checking which targeted resources currently exist..."
if gcloud run services describe "$SERVICE_NAME" --region="$REGION" >/dev/null 2>&1; then
  echo "  FOUND: Cloud Run service"
else
  echo "  Not found: Cloud Run service"
fi

ENDPOINT_ID="$(gcloud ai index-endpoints list --region="$REGION" \
  --filter="displayName=${ENDPOINT_DISPLAY_NAME}" --format='value(name)' --limit=1 2>/dev/null || true)"
INDEX_ID="$(gcloud ai indexes list --region="$REGION" \
  --filter="displayName=${INDEX_DISPLAY_NAME}" --format='value(name)' --limit=1 2>/dev/null || true)"

[[ -n "$ENDPOINT_ID" ]] && echo "  FOUND: Vertex AI endpoint $ENDPOINT_ID" || echo "  Not found: Vertex AI endpoint"
[[ -n "$INDEX_ID" ]] && echo "  FOUND: Vertex AI index $INDEX_ID" || echo "  Not found: Vertex AI index"

if gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  echo "  FOUND: Cloud Storage bucket gs://${BUCKET}"
else
  echo "  Not found: Cloud Storage bucket"
fi

if gcloud secrets describe "$SECRET_NAME" >/dev/null 2>&1; then
  echo "  FOUND: Secret Manager secret (will be preserved)"
else
  echo "  Not found: Secret Manager secret"
fi

if gcloud container images describe "$IMAGE" >/dev/null 2>&1; then
  echo "  FOUND: Container image"
else
  echo "  Not found by Container Registry lookup: image"
  warn "The gcr.io image may be backed by Artifact Registry. Verify its actual repository in the console if image cleanup is required."
fi

say "DELETION IS PERMANENT. Make sure the bucket and resources are not shared with another application."
read -r -p "To proceed, type DELETE ${PROJECT_ID}: " CONFIRM
if [[ "$CONFIRM" != "DELETE ${PROJECT_ID}" ]]; then
  say "Confirmation did not match. Nothing was deleted."
  exit 0
fi

run_step() {
  local description="$1"
  shift
  say "$description"
  if "$@"; then
    echo "  Success"
  else
    fail "$description"
  fi
}

# 1. Delete Cloud Run first so the application stops receiving requests.
if gcloud run services describe "$SERVICE_NAME" --region="$REGION" >/dev/null 2>&1; then
  run_step "1/6 - Delete Cloud Run service" \
    gcloud run services delete "$SERVICE_NAME" --region="$REGION" --quiet
else
  say "1/6 - Cloud Run service not found; skipping."
fi

# 2. Undeploy every index actually reported by the selected endpoint, then delete endpoint.
if [[ -n "$ENDPOINT_ID" ]]; then
  say "2/6 - Undeploy deployed indexes and delete Vertex AI endpoint"
  ENDPOINT_JSON="$(gcloud ai index-endpoints describe "$ENDPOINT_ID" --region="$REGION" --format=json 2>/dev/null || true)"
  if [[ -z "$ENDPOINT_JSON" ]]; then
    fail "Could not inspect Vertex AI endpoint $ENDPOINT_ID; endpoint was not deleted."
  else
    mapfile -t DEPLOYED_IDS < <(printf '%s' "$ENDPOINT_JSON" | jq -r '.deployedIndexes[]?.id // empty')
    for DEPLOYED_ID in "${DEPLOYED_IDS[@]}"; do
      if [[ -n "$DEPLOYED_ID" ]]; then
        run_step "Undeploy Vertex AI deployed index: $DEPLOYED_ID" \
          gcloud ai index-endpoints undeploy-index "$ENDPOINT_ID" \
            --deployed-index-id="$DEPLOYED_ID" --region="$REGION" --quiet
      fi
    done

    # Re-check: do not delete an endpoint if any deployed indexes remain.
    REMAINING_JSON="$(gcloud ai index-endpoints describe "$ENDPOINT_ID" --region="$REGION" --format=json 2>/dev/null || true)"
    REMAINING_COUNT="$(printf '%s' "$REMAINING_JSON" | jq '[.deployedIndexes[]?] | length' 2>/dev/null || echo 999)"
    if [[ "$REMAINING_COUNT" == "0" ]]; then
      run_step "Delete Vertex AI endpoint" \
        gcloud ai index-endpoints delete "$ENDPOINT_ID" --region="$REGION" --quiet
    else
      fail "Endpoint still reports deployed indexes; preserving endpoint. Inspect it manually."
    fi
  fi
else
  say "2/6 - Vertex AI endpoint not found; skipping."
fi

# 3. Delete the Vector Search index after endpoint undeployment/deletion.
if [[ -n "$INDEX_ID" ]]; then
  run_step "3/6 - Delete Vertex AI index" \
    gcloud ai indexes delete "$INDEX_ID" --region="$REGION" --quiet
else
  say "3/6 - Vertex AI index not found; skipping."
fi

# 4. Remove all object generations, then delete the bucket itself.
if gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  say "4/6 - Empty and delete Cloud Storage bucket"
  if gcloud storage rm --recursive --all-versions "gs://${BUCKET}/**"; then
    run_step "Delete bucket gs://${BUCKET}" \
      gcloud storage buckets delete "gs://${BUCKET}" --quiet
  else
    fail "Could not remove every object/version from gs://${BUCKET}; bucket was NOT deleted."
  fi
else
  say "4/6 - Cloud Storage bucket not found; skipping."
fi

# 5. Preserve the API key secret by default. Enable deletion only after checking dependencies.
if [[ "$DELETE_SECRET" == "true" ]]; then
  if gcloud secrets describe "$SECRET_NAME" >/dev/null 2>&1; then
    run_step "5/6 - Delete Secret Manager secret $SECRET_NAME" \
      gcloud secrets delete "$SECRET_NAME" --quiet
  else
    say "5/6 - Secret not found; skipping."
  fi
else
  say "5/6 - Preserving Secret Manager secret $SECRET_NAME."
  warn "Secret preserved intentionally. If it belongs only to this app, delete it separately after checking its consumers."
fi

# 6. Delete image using the Container Registry command used by the original script.
if gcloud container images describe "$IMAGE" >/dev/null 2>&1; then
  run_step "6/6 - Delete container image" \
    gcloud container images delete "$IMAGE" --force-delete-tags --quiet
else
  say "6/6 - Container Registry image not found; skipping."
  warn "If the image is stored in Artifact Registry, locate the exact repository and delete that image there after verifying it is not shared."
fi

say "=== Cleanup report ==="
if ((${#FAILURES[@]} == 0)); then
  echo "No command failures were reported."
else
  echo "The following operations failed or need manual attention:"
  printf '  - %s\n' "${FAILURES[@]}"
fi

if ((${#WARNINGS[@]} > 0)); then
  echo "Warnings:"
  printf '  - %s\n' "${WARNINGS[@]}"
fi

say "Verify Cloud Run, Vertex AI, Cloud Storage, Secret Manager, and Artifact Registry/Container Registry in the Google Cloud Console."
echo "This script intentionally leaves project APIs, IAM bindings, Cloud Build history/logs, and unrelated resources untouched."

if ((${#FAILURES[@]} > 0)); then
  exit 2
fi
