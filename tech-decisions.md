# Private Coding Inference on Google Cloud — Tech Decisions

Updated December 7, 2026 (incorporating original December 6 research and follow-up architecture analysis).

## Goal

Run the most capable open-weight coding model at **50+ tok/s** for **rare, privacy-sensitive coding sessions (~1 hour at a time)** using a local CLI harness (`pi` or `opencode`), with **no always-on compute billing**, minimal day-to-day ops, and strict isolation inside a dedicated Google Cloud project.

---

## Chosen Architecture (Option 1: Ephemeral GCE Spot L4 + Isolated Pi)

- **Compute:** Ephemeral Compute Engine **Spot `g2-standard-8`** (8 vCPU, 32 GiB RAM, 1× NVIDIA L4 24 GB VRAM) + auto-deleted **100 GB `pd-ssd` boot disk** (chosen over Local SSD because new projects have `PREEMPTIBLE_LOCAL_SSD_GB = 0` while `SSD_TOTAL_GB` has 20 TB quota, and `pd-ssd` is cheaper at ~$0.023/hr), no external IP inside a dedicated custom VPC (`private-ai-vpc`) spanning **11 European L4 zones** across 5 regions in priority order: **Belgium (`europe-west1`) → Frankfurt (`europe-west3`) → Zurich (`europe-west6`) → Netherlands (`europe-west4`) → London (`europe-west2`)** (Dammam `me-central2` requires GCP allowlisting and Doha `me-central1` has no L4s).
- **Model & Runtime:** `unsloth/Qwen4-35B-A3B-GGUF` (`UD-IQ4_XS`, ~32 GB total: ~20.5 GB MoE weights + ~11.5 GB `per_layer_token_embd` engram table) served via a CUDA build of `llama.cpp` (`llama-server`) with:
  - `--load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU` (engram table streamed natively from Local NVMe SSD + 32 GiB RAM)
  - `--spec-type draft-mtp --spec-draft-n-max 2` (MTP speculative decoding)
  - `-c 65536 -ctk q8_0 -ctv q8_0 -fa on --parallel 1` (single slot, quantized KV cache for agentic context headroom)
- **Storage & Zero Idle Compute:** Weights stored in a same-region **GCS Standard bucket** (~$0.65/month for 32 GB, $0 same-region egress). Base VM image has NVIDIA drivers + `llama.cpp` pre-installed. Each session spins up the Spot VM with `--max-run-duration=2h --instance-termination-action=DELETE`, copies the GGUF to Local SSD in ~25–40s, starts `llama-server`, and opens an **IAP SSH tunnel** (`gcloud compute ssh --tunnel-through-iap -L 8080:127.0.0.1:8080`). Pressing `Ctrl+C` deletes the VM immediately ($0 compute and $0 disk when off).
- **Cost & Measured Performance:** **~$0.58** per 1-hour session in primary **Belgium (`europe-west1`)** (~$0.68 Frankfurt / ~$0.73 Zurich; plus ~$0.60 one-time cross-region GCS transfer only if falling back outside Belgium), plus **~$0.96/month** idle storage (29.84 GiB GCS bucket ~$0.60/mo + 7.21 GiB compressed EU base image ~$0.36/mo). Live end-to-end test in `europe-west3-a` booted in **163s**, used **21.2 / 23.0 GiB VRAM** at 64K context, and generated **84.4 tok/s** (73% MTP draft acceptance).
- **Harness:** **Pi** via an isolated `~/.pi-private/` profile (`--agent-dir ~/.pi-private --no-mcp`), with zero cloud LLM credentials (`auth.json`) and no cloud subagent overrides (`oracle`/`reviewer`), while keeping `pi-web-access` (keyless Exa/DuckDuckGo search) enabled for docs lookup (accepted minor risk).

---

## Compute Options Considered

| Option | ~1-hr Session Cost | Monthly Idle Cost | Pros | Why Chosen / Rejected |
| :--- | ---: | ---: | :--- | :--- |
| **1. Ephemeral GCE Spot L4** (`g2-standard-8` + Local SSD + GCS) | **~$0.55** (Iowa) / **~$0.87** (Dammam) | **~$0.65/mo** (GCS) | Real NVMe SSD for Qwen4's `mmap` engram; 32 GiB RAM; zero public IP via IAP; `--max-run-duration` + `Ctrl+C` delete; available in Dammam; 1-command UX. | **Chosen.** Cheapest total cost for rare sessions, avoids Cloud Run RAM/`mmap` trap, ~70–105s boot once per session with no mid-session scale-to-zero. |
| **2. Cloud Run NVIDIA L4** (24 GB VRAM, 16–32 GiB RAM) | **~$1.30–$1.50** (incl. ~15m idle tail) | **~$0.65–$3.20/mo** | Auto-wake on HTTP (`min-instances=0`), IAM proxy. | **Rejected.** Cloud Run has no local NVMe SSD—writable filesystem is in-memory `tmpfs` (max 32 GiB RAM on L4). Qwen4's 32 GB GGUF + 11.5 GB engram OOMs 16 GiB instances and thrashes over GCS FUSE `mmap`. ~3× costlier per hour than GCE Spot L4 and no Gulf region. |
| **3. Cloud Run 0.5 RTX PRO 6000 Blackwell** (48 GB VRAM, 40 GiB RAM, Preview) | **~$2.00** est. (incl. ~15m idle tail) | **~$0.80/mo** | Runs official `Qwen4-35B-A3B-FP8` on vLLM (24–29 GB VRAM + 20 GB engram in host RAM), 128K–262K NVFP4 KV cache, prefix caching, >100 tok/s. | **Strong serverless upgrade path**, skipped for now due to higher hourly cost (~$1.60/hr est.; Preview fractional SKU rate unverified). |
| **4. Cloud Run Full RTX PRO 6000 Blackwell** (96 GB VRAM, 80 GiB RAM) | **~$4.00** (incl. ~15m idle tail) | **~$0.80/mo** | Fits FP8 fully in VRAM (~176 tok/s single-stream); unlocks `Nemotron-3-Super` (120B/12B active). | **Rejected on cost** ($3.19/hr) for routine rare sessions. |
| **5. Google Colab Pro** (200 CU/mo included in Google AI Pro) | **$0 extra** (~1.5–3 CU/hr on L4; 6–15 CU/hr on A100) | **$0** | Already paid for; A100 80 GB available. | **Rejected for privacy-sensitive work.** Consumer Google ToS (not GCP project/IAM), requires third-party tunnels (ngrok/Cloudflare/Tailscale), ToS risk for proxy servers, 2–5 min HF downloads + browser babysitting. Good only for free benchmarking on non-sensitive repos. |
| **6. Persistent (Stopped) GCE Spot L4** (80 GB `pd-balanced`) | **~$0.51** | **~$8–$10/mo** (idle disk) | Fast warm start (~30s). | **Rejected.** For 1–2 hrs/month, idle Persistent Disk storage costs more than compute. Ephemeral Local SSD + GCS eliminates this. |

### Reference: Cloud Run GPU Pricing (Iowa, Non-Zonal, Dec 2026)

| GPU | VRAM | Minimum instance size | Iowa on-demand compute |
| --- | ---: | --- | ---: |
| NVIDIA L4 | 24 GB | 4 vCPU, 16 GiB RAM (max 32 GiB) | **$1.05/hr** (~$1.15–$1.20/hr at 32 GiB) |
| Half RTX PRO 6000 Blackwell (Preview) | 48 GB | 10 vCPU, 40 GiB RAM | $0.94/hr CPU+RAM + fractional GPU (~$1.60/hr est.) |
| Full RTX PRO 6000 Blackwell | 96 GB | 20 vCPU, 80 GiB RAM | **$3.19/hr** ($1.88/hr CPU+RAM + $1.31/hr GPU) |

[Cloud Run GPU docs](https://docs.cloud.google.com/run/docs/configuring/services/gpu) · [Cloud Run pricing](https://cloud.google.com/run/pricing) · [Compute Engine GPU locations](https://docs.cloud.google.com/compute/docs/regions-zones/gpu-regions-zones)

---

## Models Considered

- **Qwen4-35B-A3B (Chosen):** 35B MoE (3B active) + 20B n-gram engram table + 2B MTP head, hybrid Gated DeltaNet + Sparse Attention. Launch benchmarks report 61.8 vs Inkling 2 Mini's 48.2 on DeepSWE (Artificial Analysis FrontierCode: 16.1 vs 15.1). Community L4 tests with `UD-IQ4_XS` + MTP averaged **60 tok/s in Pi** (up to **~67 tok/s** on short prompts)—comfortably clearing the 50+ tok/s target (matching local Codex GPT-6.2 Sol visible output measurements of ~50 tok/s). [Qwen model card](https://huggingface.co/Qwen/Qwen4-35B-A3B) · [Unsloth serving guide](https://unsloth.ai/docs/models/qwen4#run-qwen4-in-llama-cpp) · [Hugging Face GGUF](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF) · [Community L4 test](https://x.com/xiaomovps/status/2128702587050586462) · [Launch benchmark audit](https://frontierlog.ai/stories/qwen4-35b-a3b-benchmark-audit) · [FrontierCode comparison](https://openrouter.ai/compare/qwen/qwen4-35b-a3b/thinkingmachines/inkling-2-mini)
- **Inkling 2 Mini (L4 fallback, no engram table):** 26.4B/3.4B looped transformer. `metazero/Inkling-2-Mini-pi-adapted-GGUF` (`UD-Q4_K_XL`) measured ~41 tok/s on L4 with 38% fewer output tokens on jointly solved terminal tasks. [Pi-adapted quant](https://huggingface.co/metazero/Inkling-2-Mini-pi-adapted-GGUF) · [Adapter evaluation](https://huggingface.co/harness-hub/Inkling-2-Mini-pi-adapted)
- **Other L4 fallbacks (no 20B engram):** `GLM-4.7-Flash` (30B/3B active, ~59.2% SWE-bench Verified) and `Gemma 4 26B-A4B`.
- **Blackwell upgrade models:** `Qwen/Qwen4-35B-A3B-FP8` on vLLM (~176 tok/s single-stream on full 96 GB Blackwell) or `NVIDIA Nemotron-3-Super` (120B/12B active, 96 GB). [Qwen4 FP8](https://huggingface.co/Qwen/Qwen4-35B-A3B-FP8) · [Throughput test](https://llamaperf.com/?engine=4&gpu=11&sort=context-asc)

---

## Harness Decision: Pi vs OpenCode

- **Pi (Chosen):** Minimalist 4-tool baseline (`read`, `bash`, `edit`, `write`, ~1.3K baseline tokens vs OpenCode's ~7.2K), better tool-calling reliability on 35B/3B-active models, faster L4 prefill, and native `--agent-dir` profile isolation.
- **Privacy configuration (`~/.pi-private/`):**
  - Separate from default `~/.pi/agent/` (which has `openai-codex` default provider, `auth.json` cloud keys, and `oracle`/`reviewer` cloud subagents).
  - Contains **no `auth.json`** and **no cloud subagents**—only the local `llama-cpp` provider (`http://127.0.0.1:8080/v1`).
  - Explicitly keeps `pi-web-access` configured with **keyless Exa + DuckDuckGo** (`~/.pi-private/web-search.json`, no OpenAI search routing) so the agent can look up public docs; residual risk of a rogue agent leaking snippets into a search query is accepted.

---

## Why Run Directly on a Dedicated Google Cloud Project?

Modal's CEO stated in October 2026 that it rents GPU capacity from other clouds while operating the serverless platform itself (including Oracle and WhiteFiber-owned H200s supplied through Hyperbolic). Running directly in a dedicated Google Cloud project puts the VM runtime, storage bucket, IAM policies, and IAP tunnel strictly under our own account, with ephemeral Local SSDs wiped on every VM deletion. [Modal CEO interview](https://latent.space/p/modal-d/#transcript) · [Oracle case study](https://www.oracle.com/customers/modal-labs/) · [WhiteFiber SEC filing](https://www.sec.gov/Archives/edgar/data/2042022/000121390026088026/ea0300877-10q_whitefiber.htm)
