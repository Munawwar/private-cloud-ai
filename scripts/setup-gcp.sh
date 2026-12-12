#!/usr/bin/env bash
set -euo pipefail

# Idempotent one-time GCP infrastructure setup for Option 1 (Ephemeral GCE Spot L4).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/../config.env"

if [[ ! -f "${CONFIG_FILE}" ]]; then
  echo "ERROR: ${CONFIG_FILE} not found. Copy config.env.example to config.env and set PROJECT_ID + BILLING_ACCOUNT." >&2
  exit 1
fi
source "${CONFIG_FILE}"

BILLING_ACCOUNT="${1:-${BILLING_ACCOUNT:-}}"

if [[ -z "${PROJECT_ID:-}" || "${PROJECT_ID}" == "your-gcp-project-id" ]]; then
  echo "ERROR: Set PROJECT_ID in config.env to a globally unique GCP project ID." >&2
  exit 1
fi

if [[ -z "${BILLING_ACCOUNT}" || "${BILLING_ACCOUNT}" == "XXXXXX-XXXXXX-XXXXXX" ]]; then
  echo "ERROR: Set BILLING_ACCOUNT in config.env (or pass it as the first argument)." >&2
  echo "Find your billing account ID with: gcloud billing accounts list" >&2
  exit 1
fi

if ! gcloud projects describe "$PROJECT_ID" >/dev/null 2>&1; then
  gcloud projects create "$PROJECT_ID" --name="Private AI Inference"
fi

gcloud billing projects link "$PROJECT_ID" --billing-account="$BILLING_ACCOUNT"
gcloud services enable compute.googleapis.com storage.googleapis.com iap.googleapis.com iam.googleapis.com \
  --project="$PROJECT_ID"

# Dedicated custom VPC ($0/mo)
if ! gcloud compute networks describe "$VPC_NETWORK" --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud compute networks create "$VPC_NETWORK" \
    --project="$PROJECT_ID" \
    --subnet-mode=custom
fi

# Zero-cost regional subnets with Private Google Access for primary + all fallback regions
for spec in "${SUBNET_SPECS[@]}"; do
  r="${spec%%:*}"
  cidr="${spec##*:}"
  sname="private-ai-${r}"
  if ! gcloud compute networks subnets describe "$sname" --region="$r" --project="$PROJECT_ID" >/dev/null 2>&1; then
    echo "[setup-gcp] Creating subnet ${sname} (${r}, ${cidr}) with Private Google Access..."
    gcloud compute networks subnets create "$sname" \
      --project="$PROJECT_ID" \
      --network="$VPC_NETWORK" \
      --region="$r" \
      --range="$cidr" \
      --enable-private-ip-google-access
  else
    gcloud compute networks subnets update "$sname" \
      --project="$PROJECT_ID" \
      --region="$r" \
      --enable-private-ip-google-access >/dev/null
  fi
done

# Allow SSH strictly from Google IAP's TCP forwarding range ($0/mo)
if ! gcloud compute firewall-rules describe allow-ssh-from-iap-private-vpc --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud compute firewall-rules create allow-ssh-from-iap-private-vpc \
    --project="$PROJECT_ID" \
    --network="$VPC_NETWORK" \
    --direction=INGRESS \
    --action=ALLOW \
    --rules=tcp:22 \
    --source-ranges=35.235.240.0/20 \
    --target-tags="$NETWORK_TAG"
fi

# Single regional GCS bucket in primary region (~$0.61/mo for ~31 GiB)
if ! gcloud storage buckets describe "gs://${BUCKET}" --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET}" \
    --project="$PROJECT_ID" \
    --location="$REGION" \
    --default-storage-class=STANDARD \
    --uniform-bucket-level-access \
    --public-access-prevention
fi

# Least-privilege VM service account: read-only access to the model bucket
SA_SHORT="${SERVICE_ACCOUNT%%@*}"
if ! gcloud iam service-accounts describe "$SERVICE_ACCOUNT" --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud iam service-accounts create "$SA_SHORT" \
    --project="$PROJECT_ID" \
    --display-name="Private AI Ephemeral VM"
  sleep 10
fi

gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --project="$PROJECT_ID" \
  --member="serviceAccount:${SERVICE_ACCOUNT}" \
  --role="roles/storage.objectViewer" >/dev/null

echo "[setup-gcp] Done: project=${PROJECT_ID}, primary=${REGION}, bucket=gs://${BUCKET}, subnets=${#SUBNET_SPECS[@]}"
