#!/usr/bin/env bash
set -euo pipefail

# One-time (or occasional refresh) builder:
# 1. Spins up a temporary Spot L4 VM (with temporary internet access).
# 2. Compiles latest ggml-org/llama.cpp with CUDA sm_89 (L4) support and installs systemd unit.
# 3. Downloads Qwen4-35B-A3B UD-IQ4_XS GGUF shards from Hugging Face and uploads them to GCS
#    (skips shards already present in GCS).
# 4. Deletes local model files, stops the VM, creates the custom GCP image, and deletes the builder VM.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "${SCRIPT_DIR}/../config.env" ]]; then
  echo "ERROR: config.env not found. Copy config.env.example to config.env and set PROJECT_ID + BILLING_ACCOUNT." >&2
  exit 1
fi
source "${SCRIPT_DIR}/../config.env"

BUILDER_NAME="private-ai-builder-$(date +%H%M%S)"
BUILDER_ZONE=""

cleanup() {
  if [[ -n "${BUILDER_ZONE}" ]]; then
    echo "[builder] Cleaning up builder VM ${BUILDER_NAME} in ${BUILDER_ZONE}..."
    gcloud compute instances delete "${BUILDER_NAME}" \
      --project="${PROJECT_ID}" \
      --zone="${BUILDER_ZONE}" \
      --quiet >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# Grant temporary objectAdmin on the bucket to our VM SA only during the build, then revoke
echo "[builder] Granting temporary bucket write access for model upload..."
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --project="${PROJECT_ID}" \
  --member="serviceAccount:${SERVICE_ACCOUNT}" \
  --role="roles/storage.objectAdmin" >/dev/null

revoke_temp_iam() {
  gcloud storage buckets remove-iam-policy-binding "gs://${BUCKET}" \
    --project="${PROJECT_ID}" \
    --member="serviceAccount:${SERVICE_ACCOUNT}" \
    --role="roles/storage.objectAdmin" >/dev/null 2>&1 || true
}
trap 'revoke_temp_iam; cleanup' EXIT

echo "[builder] Creating temporary Spot L4 builder VM..."
for z in "${ZONES[@]}"; do
  r="${z%-*}"
  sname="private-ai-${r}"
  if gcloud compute instances create "${BUILDER_NAME}" \
      --project="${PROJECT_ID}" \
      --zone="${z}" \
      --machine-type="${MACHINE_TYPE}" \
      --provisioning-model=SPOT \
      --maintenance-policy=TERMINATE \
      --max-run-duration=2h \
      --instance-termination-action=DELETE \
      --image-family="${SOURCE_IMAGE_FAMILY}" \
      --image-project="${SOURCE_IMAGE_PROJECT}" \
      --boot-disk-type=pd-ssd \
      --boot-disk-size=100GB \
      --boot-disk-auto-delete \
      --network="${VPC_NETWORK}" \
      --subnet="${sname}" \
      --service-account="${SERVICE_ACCOUNT}" \
      --scopes=storage-full \
      --tags="${NETWORK_TAG}"; then
    BUILDER_ZONE="${z}"
    break
  fi
  echo "[builder] Zone ${z} unavailable, trying next..."
done

if [[ -z "${BUILDER_ZONE}" ]]; then
  echo "[builder] ERROR: Could not provision Spot L4 in any configured zone." >&2
  exit 1
fi

echo "[builder] Waiting for SSH via IAP on ${BUILDER_NAME} (${BUILDER_ZONE})..."
for _ in $(seq 1 40); do
  if gcloud compute ssh "${BUILDER_NAME}" \
      --project="${PROJECT_ID}" \
      --zone="${BUILDER_ZONE}" \
      --tunnel-through-iap \
      --command="echo ssh-ready" >/dev/null 2>&1; then
    break
  fi
  sleep 5
done

echo "[builder] Uploading vm-start-server.sh..."
gcloud compute scp "${SCRIPT_DIR}/vm-start-server.sh" "${BUILDER_NAME}:/tmp/vm-start-server.sh" \
  --project="${PROJECT_ID}" \
  --zone="${BUILDER_ZONE}" \
  --tunnel-through-iap

SHARDS_STR="${HF_SHARDS[*]}"

echo "[builder] Building llama.cpp (CUDA sm_89) and syncing model shards to gs://${BUCKET}/${MODEL_PREFIX}/ ..."
gcloud compute ssh "${BUILDER_NAME}" \
  --project="${PROJECT_ID}" \
  --zone="${BUILDER_ZONE}" \
  --tunnel-through-iap \
  -- -o ServerAliveInterval=30 -o ServerAliveCountMax=6 "bash -s" <<REMOTE_EOF
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "=== 1. Check GPU & install build tools ==="
nvidia-smi
sudo apt-get update -qq
sudo apt-get install -y -qq build-essential cmake ninja-build git curl libcurl4-openssl-dev pkg-config ca-certificates aria2

# Ensure CUDA toolkit (nvcc) is available
if ! command -v nvcc >/dev/null 2>&1 && [[ ! -x /usr/local/cuda/bin/nvcc ]]; then
  echo "Installing CUDA toolkit from NVIDIA apt repo..."
  curl -fsSLO https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb
  sudo dpkg -i cuda-keyring_1.1-1_all.deb
  rm -f cuda-keyring_1.1-1_all.deb
  sudo apt-get update -qq
  sudo apt-get install -y -qq cuda-toolkit-12-8
fi
export PATH="/usr/local/cuda/bin:/usr/local/cuda-12.8/bin:\${PATH}"
nvcc --version

# Ensure gcloud CLI is installed on the image for fast runtime GCS downloads
if ! command -v gcloud >/dev/null 2>&1; then
  echo "Installing google-cloud-cli..."
  sudo apt-get install -y -qq apt-transport-https gnupg
  curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg | sudo gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg
  echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" | sudo tee /etc/apt/sources.list.d/google-cloud-sdk.list >/dev/null
  sudo apt-get update -qq
  sudo apt-get install -y -qq google-cloud-cli
fi
gcloud --version | head -n 2

echo "=== 2. Build llama.cpp (CUDA sm_89 for L4) ==="
rm -rf /tmp/llama.cpp
git clone --depth 1 https://github.com/ggml-org/llama.cpp.git /tmp/llama.cpp
cmake -S /tmp/llama.cpp -B /tmp/llama.cpp/build -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DGGML_CUDA=ON \
  -DCMAKE_CUDA_ARCHITECTURES=89 \
  -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF
cmake --build /tmp/llama.cpp/build --target llama-server llama-cli -j "\$(nproc)"
sudo install -m 0755 /tmp/llama.cpp/build/bin/llama-server /usr/local/bin/llama-server
sudo install -m 0755 /tmp/llama.cpp/build/bin/llama-cli /usr/local/bin/llama-cli
/usr/local/bin/llama-server --version
rm -rf /tmp/llama.cpp

echo "=== 3. Install startup script & systemd service ==="
sudo install -m 0755 /tmp/vm-start-server.sh /usr/local/bin/vm-start-server.sh
rm -f /tmp/vm-start-server.sh

sudo tee /etc/systemd/system/private-ai.service >/dev/null <<'UNIT'
[Unit]
Description=Private AI llama-server (ephemeral L4)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/vm-start-server.sh
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable private-ai.service

echo "=== 4. Download GGUF shards from Hugging Face -> GCS (skip if present) ==="
mkdir -p /tmp/model-stage
for shard in ${SHARDS_STR}; do
  fname="\$(basename "\$shard")"
  gcs_uri="gs://${BUCKET}/${MODEL_PREFIX}/\${fname}"
  if gcloud storage ls "\${gcs_uri}" >/dev/null 2>&1; then
    echo "Already in GCS: \${gcs_uri}"
    continue
  fi
  url="https://huggingface.co/${HF_REPO}/resolve/main/\${shard}"
  echo "Downloading \${url} ..."
  aria2c -x 16 -s 16 -k 8M --file-allocation=none --console-log-level=warn -d /tmp/model-stage -o "\${fname}" "\${url}"
  echo "Uploading \${fname} -> \${gcs_uri} ..."
  gcloud storage cp "/tmp/model-stage/\${fname}" "\${gcs_uri}"
  rm -f "/tmp/model-stage/\${fname}"
done
rm -rf /tmp/model-stage

echo "=== 5. Clean image caches ==="
sudo apt-get clean
sudo rm -rf /var/lib/apt/lists/* /var/lib/private-ai/models/*
sync
echo "BUILDER REMOTE STEP COMPLETE"
REMOTE_EOF

echo "[builder] Revoking temporary bucket write access..."
revoke_temp_iam

echo "[builder] Stopping builder VM before imaging..."
gcloud compute instances stop "${BUILDER_NAME}" \
  --project="${PROJECT_ID}" \
  --zone="${BUILDER_ZONE}" \
  --quiet

echo "[builder] Creating custom image ${BASE_IMAGE_NAME} (family: ${BASE_IMAGE_FAMILY})..."
if gcloud compute images describe "${BASE_IMAGE_NAME}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  gcloud compute images delete "${BASE_IMAGE_NAME}" --project="${PROJECT_ID}" --quiet
fi

gcloud compute images create "${BASE_IMAGE_NAME}" \
  --project="${PROJECT_ID}" \
  --family="${BASE_IMAGE_FAMILY}" \
  --source-disk="${BUILDER_NAME}" \
  --source-disk-zone="${BUILDER_ZONE}" \
  --storage-location="${IMAGE_STORAGE_LOCATION}" \
  --description="Ubuntu 24.04 + NVIDIA L4 + llama.cpp (sm_89) + private-ai systemd unit"

echo "[builder] Image ${BASE_IMAGE_NAME} created successfully! Cleanup trap will delete builder VM."
