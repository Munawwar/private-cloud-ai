#!/usr/bin/env bash
set -euo pipefail

# One-time local workstation setup:
# 1. Copies the isolated pi-profile/ into ~/.pi-private/ (no cloud LLM keys, no cloud subagents).
# 2. Installs pi-web-access (keyless Exa + DuckDuckGo) into ~/.pi-private/ (optional: pass --no-web).
# 3. Symlinks bin/private-ai and bin/pi-private into ~/.local/bin/.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TARGET_DIR="${HOME}/.pi-private"
INSTALL_WEB=1

if [[ "${1:-}" == "--no-web" ]]; then
  INSTALL_WEB=0
fi

mkdir -p "${TARGET_DIR}/extensions" "${TARGET_DIR}/skills/pdf-ocr" "${HOME}/.local/bin"
chmod 700 "${TARGET_DIR}"

cp "${ROOT_DIR}/pi-profile/models.json" "${TARGET_DIR}/models.json"
cp "${ROOT_DIR}/pi-profile/web-search.json" "${TARGET_DIR}/web-search.json"
cp "${ROOT_DIR}/pi-profile/extensions/tps-status.ts" "${TARGET_DIR}/extensions/tps-status.ts"
cp "${ROOT_DIR}/pi-profile/skills/pdf-ocr/SKILL.md" "${TARGET_DIR}/skills/pdf-ocr/SKILL.md"

if [[ "${INSTALL_WEB}" == "1" ]]; then
  cp "${ROOT_DIR}/pi-profile/settings.json" "${TARGET_DIR}/settings.json"
  if command -v pi >/dev/null 2>&1; then
    echo "[setup-pi-profile] Installing npm:pi-web-access into ${TARGET_DIR}..."
    PI_CODING_AGENT_DIR="${TARGET_DIR}" pi --agent-dir "${TARGET_DIR}" install npm:pi-web-access || true
  else
    echo "[setup-pi-profile] WARNING: 'pi' not found on PATH yet. Install it first, then run:"
    echo "  PI_CODING_AGENT_DIR=~/.pi-private pi install npm:pi-web-access"
  fi
else
  cat > "${TARGET_DIR}/settings.json" <<'JSON'
{
  "theme": "dark",
  "defaultProvider": "private-gcp",
  "defaultModel": "qwen4-35b-a3b",
  "defaultThinkingLevel": "medium",
  "hideThinkingBlock": false,
  "extensions": [
    "-builtin:llama.cpp"
  ]
}
JSON
fi

ln -sf "${ROOT_DIR}/bin/private-ai" "${HOME}/.local/bin/private-ai"
ln -sf "${ROOT_DIR}/bin/pi-private" "${HOME}/.local/bin/pi-private"

echo "[setup-pi-profile] Done!"
echo "  Profile  : ${TARGET_DIR}"
echo "  Commands : ~/.local/bin/pi-private, ~/.local/bin/private-ai"
echo "  Make sure ~/.local/bin is on your PATH (export PATH=\"\$HOME/.local/bin:\$PATH\")."
