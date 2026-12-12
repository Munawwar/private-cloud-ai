# Private Cloud AI

Run **`Qwen4-35B-A3B`** (`UD-IQ4_XS` + Vision, 64K context) on an on-demand Google Cloud Spot L4 VM inside your own GCP project, paired with an isolated **`pi-private`** coding agent and offline PDF/OCR.

When you start a session, it boots a private VM, tunnels `llama-server` to `127.0.0.1:8080` over SSH, and deletes the VM and disk the moment you quit Pi. See [tech-decisions.md](tech-decisions.md) for why we picked this over Cloud Run, Blackwell, Colab Pro, and OpenCode.

## Highlights & Cost

- **Speed:** Sustains **~66.5 tok/s** across 22K+ context sessions (99% prompt-cache hit rate, **84.4 tok/s** peak on code).
- **Network privacy:** VMs launch with `--no-address` (no public IP and no outbound internet). `llama-server` binds only to `127.0.0.1:8080`, and access requires both GCP IAM and your SSH key over Google IAP.
- **Harness isolation (`~/.pi-private/`):** Separate from your normal `~/.pi` config. Contains no cloud API keys (`auth.json`), no cloud subagents, and `--no-mcp`. Includes a live `tok/s` status bar and optional keyless Exa/DuckDuckGo web search.
- **Offline PDF & OCR:** Digital PDFs use `pdftotext`. Scanned PDFs and tables run through offline `docling` or `tesseract` on your laptop (0 idle RAM/CPU). Handwriting, stamps, and charts use `pdftoppm` + Qwen4 Vision on your private L4.

| Cost item | What you pay | Notes |
| :--- | :--- | :--- |
| **Active session** (`g2-standard-8` Spot + 100 GB SSD) | **~$0.58 / hr** | Billed per second in `europe-west1` (`~$0.68` Frankfurt, `~$0.73` Zurich, `~$0.53` Iowa) |
| **Idle storage (when off)** | **~$0.97 / mo** | `30.7 GiB` GCS model bucket (`~$0.61`) + `7.2 GiB` base VM image (`~$0.36`); VPC is `$0` |
| **Cross-region failover** | **~$0.60 once** | Only charged if `europe-west1` Spot is full and failover boots in another EU region |

---

## Daily Usage

*(First time? Complete the [One-Time Setup](#one-time-setup) below before running these commands.)*

- **Single-command flow:** Run `pi-private` in any project folder. It boots a Spot L4 (~2–3 min, sweeping 11 EU zones automatically), opens Pi, and deletes the VM as soon as you exit.
- **Keep one VM warm across multiple sessions:** Run `private-ai` in one terminal (stays up until `Ctrl+C`), then run `pi-private` in any other terminal to connect immediately.

| Flag | Command | Description |
| :--- | :--- | :--- |
| `--no-session` | `pi-private` | Don't save the chat transcript locally (any other Pi flags also pass through) |
| `--duration <dur>` | Both | Set GCP's hard auto-delete timer (default `2h`, enforced even if your laptop dies) |
| `--standard` | Both | Fall back to an on-demand L4 if Spot capacity is full |
| `--keep` | `pi-private` | Leave the VM running when Pi exits (clean up later with `--cleanup`) |
| `--status` | Both | Check local `:8080` tunnel health and list running GCP VMs |
| `--cleanup` / `--delete` | Both | Delete all `private-ai-*` VMs and local tunnels, confirming 0 VMs/disks remain |

---

## One-Time Setup

Instructions for a fresh Ubuntu/Linux machine and a first-time Google Cloud account.

### 1. System packages, Node 22 & Pi

```bash
sudo apt-get update && sudo apt-get install -y git curl ca-certificates gnupg poppler-utils tesseract-ocr
```
*(On Fedora/Arch, install the equivalent `poppler-utils` and `tesseract` packages.)*

If you don't have Node 22+ (`node -v`), install it with `fnm`, then install Pi:

```bash
curl -fsSL https://fnm.vercel.app/install | bash && source ~/.bashrc
fnm install 22 && fnm use 22
npm install -g @earendil-works/pi-coding-agent
```

### 2. Google Cloud CLI (`gcloud`) & Billing ID

1. Create a GCP account with an active Billing Account at [console.cloud.google.com](https://console.cloud.google.com/).
2. Install `gcloud` on Ubuntu/Debian (other distros: [GCP install docs](https://cloud.google.com/sdk/docs/install)):
   ```bash
   curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
     | sudo gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg
   echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
     | sudo tee /etc/apt/sources.list.d/google-cloud-sdk.list >/dev/null
   sudo apt-get update && sudo apt-get install -y google-cloud-cli
   ```
3. Sign in and note your open `ACCOUNT_ID` (`XXXXXX-XXXXXX-XXXXXX`):
   ```bash
   gcloud auth login
   gcloud billing accounts list
   ```

### 3. (Optional) Offline `docling` for scanned PDFs & tables

Uses ~3 GB of local disk (CPU-only PyTorch + offline layout/OCR weights) and runs only when called:

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh && export PATH="$HOME/.local/bin:$PATH"
uv tool install docling --index-url https://download.pytorch.org/whl/cpu \
  --extra-index-url https://pypi.org/simple --index-strategy unsafe-best-match
docling-tools models download
```

### 4. Clone & configure `config.env`

```bash
git clone https://github.com/Munawwar/private-cloud-ai.git && cd private-cloud-ai
cp config.env.example config.env
```

Open `config.env` (gitignored) and set:
- `PROJECT_ID` — a globally unique lowercase ID (6–30 letters, digits, or hyphens).
- `BILLING_ACCOUNT` — your billing ID from step 2.
- *(US users: switch `REGION`, `ZONES`, `SUBNET_SPECS`, and `IMAGE_STORAGE_LOCATION` to `us-central1` / `us`.)*

### 5. Build the GCP project, base image & Pi profile

```bash
# 1. Create the GCP project, custom VPC, IAP firewall, GCS bucket, and read-only VM service account
./scripts/setup-gcp.sh

# 2. Compile llama.cpp (CUDA sm_89), upload Qwen4 + vision weights to GCS, and snapshot the base VM image (~10-15 min, ~$0.50 once)
./scripts/build-base-image.sh

# 3. Set up ~/.pi-private/ and symlink pi-private / private-ai into ~/.local/bin (pass --no-web to omit web search)
./scripts/setup-pi-profile.sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc && source ~/.bashrc
```

> **New GCP account GPU quota tip:** New accounts sometimes start with `0` L4 quota. Check with:
> ```bash
> gcloud compute regions describe europe-west1 --project="<your-project-id>" --format="json(quotas)" | grep -A2 NVIDIA_L4
> ```
> If `PREEMPTIBLE_NVIDIA_L4_GPUS` is `0`, go to **GCP Console → IAM & Admin → Quotas**, filter for `Preemptible NVIDIA L4 GPUs` in your region(s), and request `1` or `4` (typically auto-approved in a few minutes).

## License

[MIT](LICENSE)
