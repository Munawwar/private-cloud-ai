#!/usr/bin/env bash
# Shared helper library for private-ai and pi-private.
# Expects config.env to be sourced by the caller.

vm_is_healthy() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${LOCAL_PORT}/health" 2>/dev/null || true)"
  [[ "${code}" == "200" ]]
}

vm_cleanup_all() {
  echo "[private-ai] Checking for running VMs in ${PROJECT_ID}..."
  local found=0
  local line name zone
  while IFS=$'\t' read -r name zone; do
    [[ -z "${name}" ]] && continue
    found=1
    echo "[private-ai] Deleting VM ${name} (${zone})..."
    gcloud compute instances delete "${name}" \
      --project="${PROJECT_ID}" \
      --zone="${zone}" \
      --quiet
  done < <(gcloud compute instances list \
    --project="${PROJECT_ID}" \
    --filter="name~^private-ai-" \
    --format="value(name,zone)" 2>/dev/null || true)

  if [[ "${found}" == "0" ]]; then
    echo "[private-ai] No private-ai VMs running."
  fi

  # Clean up any orphaned local IAP tunnel bound to LOCAL_PORT
  if command -v pkill >/dev/null 2>&1; then
    pkill -f "127\.0\.0\.1:${LOCAL_PORT}:127\.0\.0\.1:${REMOTE_PORT}" >/dev/null 2>&1 || true
  fi

  echo "[private-ai] Remaining VMs & disks in ${PROJECT_ID}:"
  local vms disks
  vms="$(gcloud compute instances list --project="${PROJECT_ID}" --format="value(name)" 2>/dev/null || true)"
  disks="$(gcloud compute disks list --project="${PROJECT_ID}" --format="value(name)" 2>/dev/null || true)"
  echo "  VMs   : ${vms:-none (0)}"
  echo "  Disks : ${disks:-none (0)}"
}

vm_status() {
  if vm_is_healthy; then
    echo "[private-ai] Local endpoint: READY (http://127.0.0.1:${LOCAL_PORT}/v1)"
  else
    echo "[private-ai] Local endpoint: DOWN (127.0.0.1:${LOCAL_PORT})"
  fi
  echo "[private-ai] GCP VMs in ${PROJECT_ID}:"
  gcloud compute instances list --project="${PROJECT_ID}" --format="table(name,zone,machineType.basename(),status,scheduling.provisioningModel)"
}

# Provisions an ephemeral VM + opens IAP tunnel + waits until /health == 200.
# Sets global variables: VM_NAME, VM_ZONE, TUNNEL_PID.
vm_start_and_wait() {
  local duration="${1:-${MAX_RUN_DURATION}}"
  VM_NAME="private-ai-$(date +%m%d-%H%M%S)"
  VM_ZONE=""
  TUNNEL_PID=""

  echo "[private-ai] Provisioning ${PROVISIONING_MODEL} ${MACHINE_TYPE} (max ${duration}, zero external IP)..."
  local t_start
  t_start=$(date +%s)

  local metadata="model-gcs-prefix=gs://${BUCKET}/${MODEL_PREFIX},model-entry-file=${MODEL_ENTRY_FILE},mmproj-file=${MMPROJ_FILE:-mmproj-BF16.gguf},model-alias=${MODEL_ALIAS},ctx-size=${CTX_SIZE},mtp-draft-max=${MTP_DRAFT_MAX},remote-port=${REMOTE_PORT}"

  local z r sname
  for z in "${ZONES[@]}"; do
    r="${z%-*}"
    sname="private-ai-${r}"
    if gcloud compute instances create "${VM_NAME}" \
        --project="${PROJECT_ID}" \
        --zone="${z}" \
        --machine-type="${MACHINE_TYPE}" \
        --provisioning-model="${PROVISIONING_MODEL}" \
        --maintenance-policy=TERMINATE \
        --max-run-duration="${duration}" \
        --instance-termination-action=DELETE \
        --image-family="${BASE_IMAGE_FAMILY}" \
        --image-project="${PROJECT_ID}" \
        --boot-disk-type="${BOOT_DISK_TYPE}" \
        --boot-disk-size="${BOOT_DISK_SIZE}" \
        --boot-disk-auto-delete \
        --network="${VPC_NETWORK}" \
        --subnet="${sname}" \
        --no-address \
        --service-account="${SERVICE_ACCOUNT}" \
        --scopes=storage-ro \
        --tags="${NETWORK_TAG}" \
        --metadata="${metadata}" >/dev/null 2>&1; then
      VM_ZONE="${z}"
      if [[ "${r}" != "${REGION}" ]]; then
        echo "[private-ai] Using fallback EU region ${r} (one-time ~\$0.60 cross-region GCS pull)."
      fi
      break
    fi
    echo "[private-ai] Zone ${z} unavailable, trying next..."
  done

  if [[ -z "${VM_ZONE}" ]]; then
    echo "[private-ai] ERROR: Could not provision ${MACHINE_TYPE} in any zone (${ZONES[*]})." >&2
    echo "[private-ai] Tip: retry with --standard (or PROVISIONING_MODEL=STANDARD)" >&2
    return 1
  fi

  echo "[private-ai] VM ${VM_NAME} created in ${VM_ZONE}. Waiting for IAP SSH..."
  local _
  for _ in $(seq 1 40); do
    if gcloud compute ssh "${VM_NAME}" \
        --project="${PROJECT_ID}" \
        --zone="${VM_ZONE}" \
        --tunnel-through-iap \
        --command="true" >/dev/null 2>&1; then
      break
    fi
    sleep 3
  done

  echo "[private-ai] Opening IAP SSH tunnel 127.0.0.1:${LOCAL_PORT} -> VM:127.0.0.1:${REMOTE_PORT}..."
  gcloud compute ssh "${VM_NAME}" \
    --project="${PROJECT_ID}" \
    --zone="${VM_ZONE}" \
    --tunnel-through-iap \
    -- -N -L "127.0.0.1:${LOCAL_PORT}:127.0.0.1:${REMOTE_PORT}" \
       -o LogLevel=ERROR -o ServerAliveInterval=30 -o ServerAliveCountMax=3 &
  TUNNEL_PID=$!

  echo "[private-ai] Waiting for model download + llama-server warm-up (~2 min)..."
  local ready=0 i http_code
  for i in $(seq 1 120); do
    if ! kill -0 "${TUNNEL_PID}" 2>/dev/null; then
      echo "[private-ai] ERROR: IAP tunnel exited unexpectedly." >&2
      return 1
    fi
    http_code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${LOCAL_PORT}/health" 2>/dev/null || true)"
    if [[ "${http_code}" == "200" ]]; then
      ready=1
      break
    fi
    if (( i % 5 == 0 )); then
      echo "  ...still loading ($(( $(date +%s) - t_start ))s elapsed, /health=${http_code:-waiting})"
    fi
    sleep 2
  done

  if [[ "${ready}" != "1" ]]; then
    echo "[private-ai] ERROR: llama-server did not become healthy in time. Recent logs:" >&2
    gcloud compute ssh "${VM_NAME}" --project="${PROJECT_ID}" --zone="${VM_ZONE}" \
      --tunnel-through-iap --command="sudo journalctl -u private-ai.service -n 40 --no-pager" || true
    return 1
  fi

  local elapsed=$(( $(date +%s) - t_start ))
  echo ""
  echo "================================================================"
  echo "  READY in ${elapsed}s!"
  echo "  Endpoint : http://127.0.0.1:${LOCAL_PORT}/v1"
  echo "  Model    : ${MODEL_ALIAS} (ctx=${CTX_SIZE}, MTP=${MTP_DRAFT_MAX})"
  echo "  VM       : ${VM_NAME} (${VM_ZONE}, ${PROVISIONING_MODEL}, auto-delete <= ${duration})"
  echo "================================================================"
  echo ""
}

vm_delete_current() {
  if [[ -n "${TUNNEL_PID:-}" ]]; then
    kill "${TUNNEL_PID}" >/dev/null 2>&1 || true
    TUNNEL_PID=""
  fi
  if [[ -n "${VM_ZONE:-}" && -n "${VM_NAME:-}" ]]; then
    echo "[private-ai] Deleting ephemeral VM ${VM_NAME} (${VM_ZONE}) — stopping all billing..."
    gcloud compute instances delete "${VM_NAME}" \
      --project="${PROJECT_ID}" \
      --zone="${VM_ZONE}" \
      --quiet >/dev/null 2>&1 || true
    VM_ZONE=""
    echo "[private-ai] VM deleted. Billing stopped."
  fi
}
