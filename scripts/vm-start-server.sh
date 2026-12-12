#!/usr/bin/env bash
set -euo pipefail

# Runs inside the ephemeral GCE L4 VM on boot (via systemd private-ai.service).
# Downloads model shards from same-region GCS (Private Google Access, zero external IP)
# and launches llama-server bound strictly to 127.0.0.1:8080.

MODEL_DIR="/var/lib/private-ai/models"
mkdir -p "$MODEL_DIR"

meta() {
  curl -sf -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1" 2>/dev/null || true
}

GCS_PREFIX="$(meta model-gcs-prefix)"
MODEL_ENTRY="$(meta model-entry-file)"
MMPROJ_FILE="$(meta mmproj-file)"
MODEL_ALIAS="$(meta model-alias)"
CTX_SIZE="$(meta ctx-size)"
MTP_DRAFT_MAX="$(meta mtp-draft-max)"
REMOTE_PORT="$(meta remote-port)"

: "${GCS_PREFIX:?Missing instance metadata: model-gcs-prefix}"
: "${MODEL_ENTRY:?Missing instance metadata: model-entry-file}"
MMPROJ_FILE="${MMPROJ_FILE:-mmproj-BF16.gguf}"
MODEL_ALIAS="${MODEL_ALIAS:-qwen4-35b-a3b}"
CTX_SIZE="${CTX_SIZE:-65536}"
MTP_DRAFT_MAX="${MTP_DRAFT_MAX:-2}"
REMOTE_PORT="${REMOTE_PORT:-8080}"

echo "[private-ai] Syncing model shards from ${GCS_PREFIX} -> ${MODEL_DIR} ..."
T0=$(date +%s)
gcloud storage cp "${GCS_PREFIX}/*" "${MODEL_DIR}/"
T1=$(date +%s)
echo "[private-ai] Download complete in $((T1 - T0))s"

MODEL_PATH="${MODEL_DIR}/${MODEL_ENTRY}"
if [[ ! -f "$MODEL_PATH" ]]; then
  echo "[private-ai] ERROR: Expected model file not found: $MODEL_PATH" >&2
  ls -lh "$MODEL_DIR" >&2
  exit 1
fi

# Detect optional flags supported by this llama-server build
HELP_OUT="$(/usr/local/bin/llama-server --help 2>&1 || true)"
EXTRA_ARGS=()
if grep -q -- '--load-mode' <<<"$HELP_OUT"; then
  EXTRA_ARGS+=(--load-mode mmap)
fi
if grep -q -- '--lazy-mode' <<<"$HELP_OUT"; then
  EXTRA_ARGS+=(--lazy-mode on)
fi
if grep -q -- '--spec-type' <<<"$HELP_OUT" && [[ "${MTP_DRAFT_MAX}" != "0" ]]; then
  EXTRA_ARGS+=(--spec-type draft-mtp --spec-draft-n-max "${MTP_DRAFT_MAX}")
fi
if grep -q -- '--no-webui' <<<"$HELP_OUT"; then
  EXTRA_ARGS+=(--no-webui)
fi
if [[ -n "${MMPROJ_FILE}" && -f "${MODEL_DIR}/${MMPROJ_FILE}" ]] && grep -q -- '--mmproj' <<<"$HELP_OUT"; then
  EXTRA_ARGS+=(--mmproj "${MODEL_DIR}/${MMPROJ_FILE}")
  # Keep the 0.9 GB vision encoder in 32 GiB host RAM so full 64K KV cache stays safe in 24 GB VRAM
  if grep -q -- '--no-mmproj-offload' <<<"$HELP_OUT"; then
    EXTRA_ARGS+=(--no-mmproj-offload)
  fi
fi

echo "[private-ai] Starting llama-server (alias=${MODEL_ALIAS}, ctx=${CTX_SIZE}, extra=${EXTRA_ARGS[*]:-none})..."
exec /usr/local/bin/llama-server \
  -m "${MODEL_PATH}" \
  --alias "${MODEL_ALIAS}" \
  --host 127.0.0.1 \
  --port "${REMOTE_PORT}" \
  -ngl 99 \
  -ot "per_layer_token_embd=CPU" \
  -fa on \
  -c "${CTX_SIZE}" \
  -ctk q8_0 \
  -ctv q8_0 \
  -np 1 \
  --jinja \
  --temp 1.0 \
  --top-p 0.95 \
  --top-k 20 \
  --min-p 0.0 \
  "${EXTRA_ARGS[@]}"
