# Local AI Workstation (`v3.3`)

A fully local, air-gapped, security-hardened multimodal AI workstation stack engineered to run on a single **12 GB VRAM consumer GPU** (NVIDIA RTX 4070 SUPER) under **Windows 11 + WSL2 + Native CUDA 13.3**, with deterministic **0 MB gaming/idle shutdown**.

All LLM inference, vision analysis, hybrid document RAG, multilingual voice calls (DE/EN/TR), private web search, image/video generation, and sandboxed Python/MCP tool execution run locally with **zero cloud APIs and zero telemetry**.

---

## Engineering Highlights

- **Verified 100% GPU Co-Residency on 12 GB VRAM:** Deterministic KV-cache sizing (`FLASH_ATTENTION=1`, `q8_0` KV-cache) allows `gemma4:12b` (16k), `qwen3.5:9b-64k` (64k), or `qwen3:14b-8k` (8k) to stay resident in GDDR6X **simultaneously** alongside `bge-m3:latest` without eviction thrashing.
- **Deterministic VRAM Time-Multiplexing (`ollama_vram_guard`):** Custom ComfyUI node with a Pre-Prompt hook (`keep_alive: 0` → frees ~11 GiB in < 200 ms), Post-Decode VRAM release, and a `PromptQueue.task_done` fail-safe hook that guarantees VRAM recovery even on job errors or cancellations.
- **2.56× Faster Diffusion Attention:** Native Windows PyTorch + CUDA 13.0 + `triton-windows` + `SageAttention` accelerates BF16 attention at `seq=8192` from `17.33 ms` to `6.75 ms` (`Chroma1-HD` `1024×1024` @ `2.75 s/step`).
- **5-Layer Defense-in-Depth Security:**
  1. Reboot-proof Windows Firewall (`harden_firewall.ps1`) isolating native ports `11434` & `8188` to WSL2 only while blocking physical LAN, guest Wi-Fi, and VPN/Tailscale.
  2. Single TLS 1.3 + HTTP/3 edge ingress via Caddy 2 (`:3000`) with HSTS and local PKI (enabling mobile browser microphone access).
  3. **4 micro-segmented Docker bridge networks**, including an air-gapped `jupyter_sandbox` (`internal: true`, zero internet egress, zero host route), `cap_drop: ALL`, `no-new-privileges`, `pids_limit`, and SHA256 digest pinning on every image.
  4. Strict RBAC (`sync_webui_config.py`): admin-only Jupyter Code Interpreter and MCP workspace tools; household/standard users isolated from host files.
  5. Hardened FastMCP tool server (`mcp-tools/server.py`) with manual redirect-hop DNS/IP SSRF validation (`ip.is_global`), 2 MB stream cap, and ReDoS/exponent-DoS guards.
- **0 MiB VRAM Multilingual Audio Pipeline:** CPU-bound `Faster-Whisper` (INT8) + custom FastAPI `tts-router` v2.1 auto-detecting German, English, and Turkish per sentence (< 1 ms) across 5 local Piper ONNX voices and Kokoro-82M.

---

## System Architecture

```mermaid
flowchart TB
    subgraph USER["Clients & Private LAN (192.168.1.0/24 · Windows Private Profile)"]
        BROWSER["Desktop Browser · https://localhost:3000\nTLS 1.3 + HTTP/3 | admin (Full Access incl. MCP & Jupyter)"]
        MOBILE["Mobile / LAN Client · https://192.168.1.100:3000\nTLS 1.3 + Voice Call | user (Chat/RAG/Voice/Media, no Host Workspace)"]
    end

    subgraph DOCKER["Docker Desktop (WSL2 · 8 Containers · 4 Bridge Networks · 8.69 GiB Mem Cap)"]
        subgraph EDGE["edge_net"]
            CADDY["Caddy 2 Reverse Proxy (:3000 TCP/UDP, 192m)\ntls internal · HSTS · HTTP/3"]
        end

        WEBUI["Open WebUI v0.14.0 (:8080, 2816m)\nOMP/MKL=6 P-Cores · SQLite + ChromaDB + bge-reranker-v2-m3"]

        subgraph SVC["services_net (Isolated from Jupyter & MCP)"]
            SPEACHES["Speaches CPU (:8000, 1536m, 0 VRAM)\nFaster-Whisper INT8 + Kokoro-82M (EN)"]
            TTS["TTS-Router v2.1 (:8001, 640m, cap_drop: ALL)\nAuto DE/EN/TR (< 1 ms) · 5 Piper ONNX + Kokoro"]
            DOCLING["Docling Serve CPU (:5001, 2048m)\nPDF/DOCX -> Table-Preserving Markdown"]
            SEARX["SearXNG (:8080, 384m)\nPrivate Local Metasearch (JSON)"]
        end

        subgraph MCPNET["mcp_net (Admin-Only)"]
            MCP["MCP Server v1.1 (:8002/mcp, 256m, cap_drop: ALL)\n7 Tools on /workspace · DNS/IP-SSRF · 2 MB Cap"]
        end

        subgraph SANDBOX["jupyter_sandbox (internal: true · AIR-GAP)"]
            JUPYTER["Jupyter Sandbox (:8888, 1024m, cap_drop: ALL)\nPython 3.12 · 0 Internet Egress · 0 Host Route"]
        end
    end

    subgraph HOST["Windows 11 Host (Native CUDA 13.3 + ~24 GB Free DDR5 · Firewall v3.3: WSL2-Only)"]
        OLLAMA["Ollama 0.40.22 (:11434 · WSL2-Only)\nFLASH_ATTN=1 · KV=q8_0 · MAX_LOADED=2"]
        COMFY["ComfyUI v0.49.0 (:8188 · SageAttention · --reserve-vram 0.4)\nChroma1-HD · Qwen-Image-Edit 4-Step · Wan 2.2 TI2V-5B\nollama_vram_guard v2"]
    end

    subgraph GPU["NVIDIA RTX 4070 SUPER (12,282 MiB GDDR6X · 504.2 GB/s) — Time-Multiplexed"]
        VRAM["Mode A (Chat/RAG): LLM + bge-m3 100% GPU (9.5-11.0 GiB)\nMode B (Media): Ollama 0 MiB + ComfyUI SageAttention (9.4-11.0 GiB)"]
    end

    BROWSER --> CADDY
    MOBILE --> CADDY
    CADDY --> WEBUI
    WEBUI --> SPEACHES
    WEBUI --> TTS
    TTS --> SPEACHES
    WEBUI --> DOCLING
    WEBUI --> SEARX
    WEBUI --> MCP
    WEBUI --> JUPYTER
    WEBUI -->|host.docker.internal:11434| OLLAMA
    WEBUI -->|host.docker.internal:8188| COMFY
    COMFY -.->|Pre-Prompt keep_alive=0| OLLAMA
    OLLAMA --> VRAM
    COMFY --> VRAM
```

---

## Verified 12 GB VRAM Co-Residency Benchmarks

Measured on **NVIDIA GeForce RTX 4070 SUPER (12,282 MiB GDDR6X, 504.2 GB/s)**, **Intel Core i5-14400F (6 P-Cores + 4 E-Cores, no iGPU)**, **32 GB DDR5**, with `OLLAMA_FLASH_ATTENTION=1` and `OLLAMA_KV_CACHE_TYPE=q8_0`:

| Concurrent Model Pair | GGUF Architecture & KV Budget | `ollama ps` | VRAM Used / Free | Throughput |
| :--- | :--- | :--- | ---: | ---: |
| `gemma4:12b` (16k) + `bge-m3` | 40 SWA (`1024`) + 8 MQA (`kv=1`) + Vision/Audio; KV ~321 MiB | Both **100% GPU** | `10,837 / 1,161 MiB` | **85.7 tok/s** |
| `qwen3.5:9b-64k` (64k) + `bge-m3` | 24 Gated-DeltaNet + 8 Full-Attn (`kv=4`) + Vision; KV 1,088 MiB | Both **100% GPU** | `9,537 / 2,461 MiB` | **72.2 tok/s** |
| `qwen3:14b-8k` (8k) + `bge-m3` | 40 Dense-GQA (`kv=8`, 85 KiB/tok → 680 MiB KV @ 8k) | Both **100% GPU** | `11,043 / 955 MiB` | **47.2 tok/s** |
| `gemma4:26b` (16k, standalone) | Sparse-MoE 26B-A4B (128 experts, 8 active, 17.44 GiB) | GPU + DDR5 | `~10.5 GiB + 8.5 GB` | **38.8 tok/s** |

---

## Repository Layout

```text
local-ai-workstation/
├── README.md                              # Project overview, architecture & quickstart
├── ARCHITECTURE.md                        # Full technical specification, rebuild guide & E2E tests
├── LICENSE                                # MIT License
├── docs/
│   ├── Architecture_and_Operations_Spec.pdf  # Print-ready DIN-A4 technical specification
│   └── architecture.mmd                   # Mermaid source diagram
├── scripts/
│   ├── Start-AI-Stack.ps1                 # Deterministic startup sequence (Ollama -> Docker -> Sync -> ComfyUI)
│   ├── Stop-AI-Stack.ps1                  # Clean 0 MB shutdown (VRAM unload -> ComfyUI -> Docker -> wsl --shutdown)
│   └── harden_firewall.ps1                # Reboot-proof Windows Firewall v3.3 (WSL2-only host ports)
├── ollama/
│   ├── Modelfile.qwen35-64k               # 64k long-context profile with presence_penalty 1.2
│   └── Modelfile.qwen3-14b-8k             # 8k co-residency profile for 14B Dense + bge-m3
├── docker/
│   ├── docker-compose.yml                 # 8 SHA256-pinned services across 4 isolated bridge networks
│   ├── .env.example                       # Secret template (WEBUI_SECRET_KEY, JUPYTER_TOKEN)
│   ├── Caddyfile.example                  # TLS 1.3 / HTTP/3 reverse proxy template
│   ├── sync_webui_config.py               # Idempotent SQLite configuration & RBAC sync
│   ├── searxng/settings.yml.example       # Private local metasearch config template
│   ├── jupyter/Dockerfile                 # Air-gapped Python 3.12 data-science sandbox
│   ├── mcp-tools/{Dockerfile, server.py}  # SSRF-/ReDoS-hardened FastMCP server (7 tools)
│   └── tts-router/{Dockerfile, app.py}    # Multilingual DE/EN/TR FastAPI TTS router v2.1
└── comfyui/
    ├── custom_nodes/ollama_vram_guard/__init__.py  # Pre-prompt eviction + Post/Fail-Safe VRAM cleanup
    └── workflows/                         # API workflows for Chroma1-HD, Qwen-Image-Edit & Wan 2.2
```

---

## Quickstart

For the complete 5-phase from-scratch rebuild guide, pinned commits, model weight list, and 6 objective end-to-end verification tests, see **[ARCHITECTURE.md](ARCHITECTURE.md)** or **[docs/Architecture_and_Operations_Spec.pdf](docs/Architecture_and_Operations_Spec.pdf)**.

1. **Copy templates & generate secrets:**
   - Copy `docker/.env.example` → `docker/.env` and generate random hex values for `WEBUI_SECRET_KEY` (32 hex) and `JUPYTER_TOKEN` (48 hex).
   - Copy `docker/Caddyfile.example` → `docker/Caddyfile` and set your static LAN IP / local hostname.
   - Copy `docker/searxng/settings.yml.example` → `docker/searxng/settings.yml` and set a random 64-hex `secret_key`.
2. **Apply Windows Firewall hardening (once, as Administrator):**
   Adjust `$LanSubnet` in `scripts/harden_firewall.ps1` and execute it elevated.
3. **Pull Ollama models & build custom profiles:**
   Set the 9 `OLLAMA_*` user environment variables listed in [ARCHITECTURE.md](ARCHITECTURE.md) and create the custom Modelfiles.
4. **Launch the stack:**
   Run `scripts/Start-AI-Stack.ps1` to start Ollama, all 8 Docker containers, run `sync_webui_config.py`, and launch native ComfyUI with SageAttention.
5. **Return to 0 MB idle / gaming mode:**
   Run `scripts/Stop-AI-Stack.ps1`.

---

## Third-Party Projects & Licenses

This repository contains only original orchestration scripts, Dockerfiles, custom services (`tts-router`, `mcp-tools`, `ollama_vram_guard`), configuration templates, and documentation under the [MIT License](LICENSE). Model weights and third-party services are not bundled and remain governed by their respective upstream licenses:

- **Open WebUI**, **Ollama** (`llama.cpp`), **ComfyUI**, **ComfyUI-GGUF**, **Caddy 2**, **Docling Serve**, **SearXNG**, **Speaches** (`Faster-Whisper`, `Kokoro-82M`), **Piper TTS**, **Jupyter Server**, **SageAttention**.
- PDF specification typography uses **STIX Two Text**, **Barlow**, and **Fira Code** (SIL Open Font License 1.1).
