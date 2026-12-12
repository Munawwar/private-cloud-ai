# Private Cloud AI (Ephemeral GCP Spot L4 + Isolated Pi)

Run **`Qwen4-35B-A3B`** (`UD-IQ4_XS` + native Vision) at **65–85 tok/s** inside your own dedicated Google Cloud project with **zero external IP**, **zero always-on compute billing**, **100% offline PDF/OCR**, and an isolated **`pi-private`** coding harness.

- **Active cost:** **~$0.58/hr** in Belgium (`europe-west1` Spot L4), billed per second and deleted automatically when you quit Pi.
- **Idle cost when off:** **~$0.97/month** total (GCS model bucket + compressed base VM image; `$0` compute, `$0` VPC/subnets).
- **Real measured throughput:** **66.5 tok/s** sustained across a 22.7K-context Pi session (99% prompt cache hit rate, **84.4 tok/s** peak on code).

See [tech-decisions.md](tech-decisions.md) for all alternatives evaluated (Cloud Run L4, Half/Full RTX PRO 6000 Blackwell, Colab Pro, OpenCode vs Pi) and why this architecture was chosen.

---

## Fresh Ubuntu / Linux + First-Time GCP Setup Guide

Everything below assumes a **brand-new Ubuntu/Debian Linux machine** and a **first-time Google Cloud user**.

### Step 1: Install Local System Prerequisites

```bash
sudo apt-get update
sudo apt-get install -y git curl ca-certificates gnupg poppler-utils tesseract-ocr
```
*(Ubuntu/Debian: `poppler-utils` gives `pdftotext`, `pdftoppm`, and `pdfinfo`; `tesseract-ocr` provides lightweight offline OCR. On Fedora/Arch, install the equivalent `poppler-utils` and `tesseract` packages.)*

### Step 2: Install Node.js (>= 22) and the Pi Coding Agent

If you don't have Node.js 22+ installed yet (check with `node -v`):

```bash
curl -fsSL https://fnm.vercel.app/install | bash
source ~/.bashrc
fnm install 22
fnm use 22
```

Install the **Pi coding agent**:

```bash
npm install -g @earendil-works/pi-coding-agent
pi --version
```

### Step 3: Install & Authenticate the Google Cloud CLI (`gcloud`)

1. **Create a Google Cloud account & Billing Account** at [console.cloud.google.com](https://console.cloud.google.com/) (a credit/debit card billing account is required to provision GPUs).
2. **Install `gcloud` on Ubuntu/Debian** (see [official GCP docs](https://cloud.google.com/sdk/docs/install) for other distros):
   ```bash
   curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
     | sudo gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg
   echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
     | sudo tee /etc/apt/sources.list.d/google-cloud-sdk.list >/dev/null
   sudo apt-get update && sudo apt-get install -y google-cloud-cli
   ```
3. **Log in and grab your Billing Account ID:**
   ```bash
   gcloud auth login
   gcloud billing accounts list
   ```
   Copy the `ACCOUNT_ID` where `OPEN` is `True` (looks like `012345-ABCDEF-678901`).

### Step 4: (Optional) Install Offline `Docling` for Scanned-PDF & Table OCR

If you want 100% offline conversion of complex or image-only scanned PDFs into clean Markdown (uses 0 RAM/CPU until invoked; ~3 GB disk total):

```bash
# Install uv (fast Python tool manager)
curl -LsSf https://astral.sh/uv/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"

# Install Docling with lean CPU-only PyTorch (~1.6 GB instead of ~5 GB CUDA)
uv tool install docling \
  --index-url https://download.pytorch.org/whl/cpu \
  --extra-index-url https://pypi.org/simple \
  --index-strategy unsafe-best-match

# Pre-download Docling's open-source layout + RapidOCR models (~1.4 GB) for 100% offline use
docling-tools models download
```

### Step 5: Clone This Repo & Create Your Local `config.env`

```bash
git clone https://github.com/Munawwar/private-cloud-ai.git
cd private-cloud-ai
cp config.env.example config.env
```

Edit `config.env` (this file is **gitignored** so your personal IDs never get committed):
- Set **`PROJECT_ID`** to a globally unique lowercase ID (e.g. `myname-private-ai`).
- Set **`BILLING_ACCOUNT`** to the ID from `gcloud billing accounts list`.
- *(Optional)* If you are in the US, change `REGION`, `ZONES`, `SUBNET_SPECS`, and `IMAGE_STORAGE_LOCATION` to `us-central1` (`us`) for ~$0.53/hr Spot L4s.

### Step 6: Run One-Time GCP, Base Image, and Pi Profile Setup

1. **Create the GCP project, custom VPC, IAP firewall, GCS bucket, and read-only service account:**
   ```bash
   ./scripts/setup-gcp.sh
   ```
   > **First-time GCP GPU quota note:** Brand-new GCP accounts sometimes start with `0` L4 GPU quota. Check with:
   > ```bash
   > gcloud compute regions describe europe-west1 --project="<your-project-id>" --format="json(quotas)" | grep -A2 NVIDIA_L4
   > ```
   > If `PREEMPTIBLE_NVIDIA_L4_GPUS` is `0`, go to **GCP Console → IAM & Admin → Quotas**, filter for `Preemptible NVIDIA L4 GPUs` in your target region(s), and request an increase to `1` or `4` (usually auto-approved in minutes for accounts with an active billing profile).

2. **Build the reusable base VM image & upload model weights to your GCS bucket (~10–15 min, ~$0.50 one-time cost):**
   ```bash
   ./scripts/build-base-image.sh
   ```
   This spins up a temporary Spot L4 VM, compiles `llama.cpp` with CUDA `sm_89` (L4), uploads `Qwen4-35B-A3B` (`UD-IQ4_XS` + `mmproj-BF16.gguf`, ~30.7 GiB total) to your private GCS bucket, snapshots `private-ai-l4-base-v2`, and deletes the temporary VM.

3. **Install the isolated `~/.pi-private/` profile and `~/.local/bin` symlinks:**
   ```bash
   ./scripts/setup-pi-profile.sh
   # Or pass --no-web if you don't want keyless Exa/DuckDuckGo web search enabled:
   # ./scripts/setup-pi-profile.sh --no-web
   ```
   Make sure `~/.local/bin` is on your `PATH`:
   ```bash
   echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
   source ~/.bashrc
   ```

---

## Daily Usage

### Single-command flow (recommended for most sessions)

Run **`pi-private`** inside any repository:

```bash
pi-private                     # auto-starts Spot L4 (~2–3 min), opens Pi, auto-deletes VM on exit
pi-private --no-session        # same, without saving local Pi transcript
pi-private --duration 3h       # custom GCP hard auto-delete cap (default: 2h)
pi-private --standard          # on-demand L4 fallback if Spot is scarce
```

- When you quit Pi (or if Pi crashes), `pi-private` automatically closes the IAP tunnel and deletes the VM so billing stops immediately.
- If a VM is **already running** on `127.0.0.1:8080`, opening another `pi-private` connects instantly and will **not** delete the VM when that second Pi exits.

### Multi-session / switching repos without rebooting

To keep one Spot L4 warm while switching between repositories:

1. Terminal 1: `private-ai` (keeps the Spot L4 warm until you press **`Ctrl+C`**).
2. Any other terminal(s): `pi-private` (reuses the running VM immediately; `llama-server` uses 1 slot so simultaneous requests queue cleanly).

### Status & emergency cleanup

```bash
pi-private --status            # check local tunnel + any running VMs in your GCP project
pi-private --cleanup           # (or --delete) delete any leftover VMs & tunnels, verify 0 remaining
```

Even if your laptop loses power completely, GCP enforces `--max-run-duration=2h --instance-termination-action=DELETE`.

---

## Architecture & Security Summary

- **Dedicated GCP Project & Custom VPC:** Ephemeral VMs launch with `--no-address` (zero public IP) inside `private-ai-vpc` with zero-cost Private Google Access subnets across all 5 EU L4 regions. Model weights pull from your single regional GCS bucket over Google's private backbone. SSH is allowed solely from Google's IAP range (`35.235.240.0/20`), and `llama-server` binds strictly to `127.0.0.1:8080`.
- **Least-privilege VM SA:** `private-ai-vm@<your-project-id>.iam.gserviceaccount.com` has read-only access (`roles/storage.objectViewer`) to your model bucket only.
- **Isolated Pi Profile (`~/.pi-private/`, template in `pi-profile/`):**
  - Only provider: `private-gcp/qwen4-35b-a3b` (`http://127.0.0.1:8080/v1`, `thinking: yes`, `images: yes`).
  - **No `auth.json`** (zero cloud LLM API keys), **no cloud subagent overrides**, **no MCP** (`--no-mcp`).
  - **Footer TPS status line** (`extensions/tps-status.ts`): displays per-turn `tok/s · TTFT · cache %` in Pi's footer.
  - **100% Local PDF/OCR + Private Vision** (`skills/pdf-ocr/SKILL.md` + offline `docling` + `mmproj-BF16.gguf` on L4):
    - Digital PDFs: `pdftotext` (instant, offline).
    - Scanned image-only PDFs & complex tables: `HF_HUB_OFFLINE=1 docling` (offline on your laptop, clean Markdown; 0 RAM/CPU when unused).
    - Handwriting, checkboxes, stamps, charts: `pdftoppm -png` + Pi's built-in `read` tool analyzed by **Qwen4-35B-A3B Vision** (`mmproj-BF16.gguf` loaded with `--no-mmproj-offload` in VM host RAM so your 64K KV cache stays safe in VRAM).
  - Optional `pi-web-access` configured with keyless **Exa + DuckDuckGo** (`web-search.json`, no OpenAI routing); omit with `./scripts/setup-pi-profile.sh --no-web`.

---

## Cost Summary (EU Multi-Region Failover, Primary: Belgium `europe-west1`)

- **Active 1-hour session (`g2-standard-8` Spot + 100 GB `pd-ssd`):** **~$0.58** in Belgium (`~$0.68` Frankfurt / `~$0.73` Zurich), billed per second and deleted immediately on exit. *(Fallback outside your bucket's region adds a one-time ~$0.60 cross-region GCS pull for that session.)*
- **Idle monthly cost when off:** **~$0.97/month** total:
  - Regional GCS bucket (`30.68 GiB`: Qwen4 GGUF + `mmproj-BF16.gguf`, Standard): **~$0.61/mo**
  - Global EU base image (`7.21 GiB` compressed archive): **~$0.36/mo**
  - Custom VPC, subnets, Private Google Access, IAP firewall, service account: **$0/mo**
- *EU failover order:* `europe-west1` (Belgium) → `europe-west3` (Frankfurt) → `europe-west6` (Zurich) → `europe-west4` (Netherlands) → `europe-west2` (London) — 11 L4 zones total, with zero extra idle cost for fallbacks.

---

## Maintenance & Verification

- **Rebuild `llama.cpp` or update model shards:** `./scripts/build-base-image.sh`
- **Re-apply GCP project / VPC / IAM / bucket setup:** `./scripts/setup-gcp.sh`
- **Verify zero running VMs or orphaned disks:** `pi-private --cleanup`

## License

[MIT](LICENSE)
