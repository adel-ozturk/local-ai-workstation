# Local AI Workstation

My self-hosted AI setup running on a single Windows 11 desktop with an **RTX 4070 SUPER (12 GB VRAM)**, an **i5-14400F**, and **32 GB DDR5**.

I wanted local chat, document RAG, voice calls (German, English, Turkish), image/video generation, web search, and a Python sandbox on one machine without paying for cloud APIs or leaving heavy background processes running when I want to game. Running `Stop-AI-Stack.ps1` unloads Ollama, stops ComfyUI and Docker, and runs `wsl --shutdown` so the GPU and RAM go back to idle.

## How the pieces fit together

```mermaid
flowchart TB
    subgraph USER["Clients (Private LAN 192.168.1.0/24)"]
        BROWSER["Desktop · https://localhost:3000\nTLS 1.3 + HTTP/3 | admin (full access)"]
        MOBILE["Phone / LAN · https://192.168.1.100:3000\nTLS 1.3 + Voice | standard user (no host workspace)"]
    end

    subgraph DOCKER["Docker Desktop (WSL2 · 8 containers · 4 bridge networks · 8.69 GiB cap)"]
        subgraph EDGE["edge_net"]
            CADDY["Caddy 2 (:3000 TCP/UDP, 192m)\ntls internal · HSTS · HTTP/3"]
        end

        WEBUI["Open WebUI v0.14.0 (:8080, 2816m)\nOMP/MKL=6 P-cores · SQLite + ChromaDB + bge-reranker-v2-m3"]

        subgraph SVC["services_net"]
            SPEACHES["Speaches CPU (:8000, 1536m, 0 VRAM)\nFaster-Whisper small INT8 + Kokoro-82M"]
            TTS["TTS-Router (:8001, 640m, cap_drop: ALL)\nAuto DE/EN/TR · 5 Piper ONNX + Kokoro"]
            DOCLING["Docling Serve CPU (:5001, 2048m)\nPDF/DOCX -> Markdown"]
            SEARX["SearXNG (:8080, 384m)\nLocal metasearch (JSON)"]
        end

        subgraph MCPNET["mcp_net (admin only)"]
            MCP["MCP Server (:8002/mcp, 256m, cap_drop: ALL)\n7 tools on /workspace · SSRF checks"]
        end

        subgraph SANDBOX["jupyter_sandbox (internal: true)"]
            JUPYTER["Jupyter (:8888, 1024m, cap_drop: ALL)\nPython 3.12 · no internet · no host route"]
        end
    end

    subgraph HOST["Windows 11 host (native CUDA 13.3 + ~24 GB free DDR5)"]
        OLLAMA["Ollama 0.40.22 (:11434 · WSL2 only)\nFLASH_ATTN=1 · KV=q8_0 · MAX_LOADED=2"]
        COMFY["ComfyUI v0.49.0 (:8188 · SageAttention · --reserve-vram 0.4)\nChroma1-HD · Qwen-Image-Edit · Wan 2.2 TI2V-5B\nollama_vram_guard"]
    end

    subgraph GPU["RTX 4070 SUPER (12,282 MiB GDDR6X · 504.2 GB/s)"]
        VRAM["Chat/RAG: LLM + bge-m3 on GPU (9.5-11.0 GiB)\nImage/Video: Ollama unloaded + ComfyUI (9.4-11.0 GiB)"]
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
    COMFY -.->|keep_alive=0| OLLAMA
    OLLAMA --> VRAM
    COMFY --> VRAM
```

## Design notes

### Fitting LLM + RAG + diffusion into 12 GB VRAM
Because the i5-14400F has no iGPU, Windows and the browser already take ~800–1,050 MiB of VRAM at idle. With `OLLAMA_FLASH_ATTENTION=1` and `OLLAMA_KV_CACHE_TYPE=q8_0`, the embedding model (`bge-m3:latest`, ~799 MiB runtime delta) stays loaded on the GPU alongside any of the three main chat models without constant reloading:

| Model pair | Architecture and KV cache | `ollama ps` | VRAM used / free | Speed |
| :--- | :--- | :--- | ---: | ---: |
| `gemma4:12b` (16k) + `bge-m3` | 40 SWA (`1024`) + 8 MQA (`kv=1`) + vision/audio; KV ~321 MiB | Both 100% GPU | `10,837 / 1,161 MiB` | 85.7 tok/s |
| `qwen3.5:9b-64k` (64k) + `bge-m3` | 24 Gated-DeltaNet + 8 Full-Attn (`kv=4`) + vision; KV 1,088 MiB | Both 100% GPU | `9,537 / 2,461 MiB` | 72.2 tok/s |
| `qwen3:14b-8k` (8k) + `bge-m3` | 40 Dense-GQA (`kv=8`, 85 KiB/tok, 680 MiB KV at 8k) | Both 100% GPU | `11,043 / 955 MiB` | 47.2 tok/s |
| `gemma4:26b` (16k, alone) | Sparse-MoE 26B-A4B (128 experts, 8 active, 17.44 GiB) | GPU + DDR5 | `~10.5 GiB + 8.5 GB` | 38.8 tok/s |

Image and video jobs can't share 12 GB with a loaded LLM, so I wrote a small ComfyUI custom node (`comfyui/custom_nodes/ollama_vram_guard/__init__.py`). Before a ComfyUI prompt runs, it sends `keep_alive: 0` to Ollama to clear ~11 GiB in under 200 ms. After decoding (and in a `PromptQueue.task_done` hook if a job fails or gets cancelled), it frees ComfyUI's VRAM so Ollama can take over again.

ComfyUI runs natively on Windows with CUDA 13.0, `triton-windows`, and `SageAttention`. On the 4070 SUPER, BF16 attention at `seq=8192` drops from 17.33 ms to 6.75 ms (2.56x faster), which puts a `1024x1024` Chroma1-HD render at roughly 2.75 s/step.

### Network isolation and security
- **Host firewall (`scripts/harden_firewall.ps1`):** Disables Windows' default `Query User` rules for Ollama, Docker Desktop, and `uv` Python. Ports `11434` and `8188` only accept traffic from WSL2 subnets (`172.16.0.0/12`, `192.168.112.0/20`) and block physical LAN, Wi-Fi, and VPN ranges.
- **Single HTTPS entry point (`docker/Caddyfile.example`):** Caddy listens on `:3000` with `tls internal`, HSTS, and HTTP/3. Installing the local root CA on my phone lets mobile browsers use the microphone for voice calls.
- **Separate Docker networks (`docker/docker-compose.yml`):** Eight SHA256-pinned containers split across `edge_net`, `services_net`, `mcp_net`, and `jupyter_sandbox`. The Jupyter network is set to `internal: true`, so Python code has no internet access and no route to the host. Every container has `no-new-privileges:true`, a `pids_limit`, and a memory cap (8.69 GiB total).
- **Roles and MCP hardening (`docker/sync_webui_config.py`, `docker/mcp-tools/server.py`):** Signups are off. Standard user accounts can use chat, RAG, voice, and media generation, but Jupyter and MCP tools are restricted to the admin account. The MCP web-fetch tool disables auto-redirects, resolves DNS on every hop to verify `ip.is_global`, caps responses at 2 MB, and limits regex/math inputs.

### CPU-only voice pipeline
Speech-to-text (`Faster-Whisper small`, INT8) and English TTS (`Kokoro-82M`) run on the CPU inside `speaches` so audio never touches VRAM. `docker/tts-router/app.py` is a small FastAPI service that detects German, English, or Turkish per sentence in under 1 ms and routes German/Turkish to five local Piper ONNX voices and English to Kokoro.

## Repository layout

```text
local-ai-workstation/
├── README.md
├── ARCHITECTURE.md                        # Full technical reference, model list & rebuild steps
├── LICENSE                                # MIT
├── docs/
│   ├── Architecture_and_Operations_Spec.pdf  # 2-page A4 reference sheet
│   └── architecture.mmd
├── scripts/
│   ├── Start-AI-Stack.ps1                 # Starts Ollama, Docker, config sync & ComfyUI
│   ├── Stop-AI-Stack.ps1                  # Unloads VRAM, stops services & runs wsl --shutdown
│   └── harden_firewall.ps1                # Windows Firewall rules for WSL2-only host ports
├── ollama/
│   ├── Modelfile.qwen35-64k
│   └── Modelfile.qwen3-14b-8k
├── docker/
│   ├── docker-compose.yml
│   ├── .env.example
│   ├── Caddyfile.example
│   ├── sync_webui_config.py
│   ├── searxng/settings.yml.example
│   ├── jupyter/Dockerfile
│   ├── mcp-tools/{Dockerfile, server.py}
│   └── tts-router/{Dockerfile, app.py}
└── comfyui/
    ├── custom_nodes/ollama_vram_guard/__init__.py
    └── workflows/                         # Chroma1-HD, Qwen-Image-Edit, Wan 2.2
```

## Getting started

Full rebuild instructions, pinned commits, and verification commands are in [ARCHITECTURE.md](ARCHITECTURE.md) (and as a 2-page printable A4 sheet in [docs/Architecture_and_Operations_Spec.pdf](docs/Architecture_and_Operations_Spec.pdf)).

1. Copy the three `.example` templates and fill in local values:
   - `docker/.env.example` -> `docker/.env` (`WEBUI_SECRET_KEY` 32 hex, `JUPYTER_TOKEN` 48 hex)
   - `docker/Caddyfile.example` -> `docker/Caddyfile` (your workstation's static LAN IP / hostname)
   - `docker/searxng/settings.yml.example` -> `docker/searxng/settings.yml` (64-hex `secret_key`)
2. Edit `$LanSubnet` in `scripts/harden_firewall.ps1` to match your LAN and run it once as Administrator.
3. Set the `OLLAMA_*` user environment variables listed in [ARCHITECTURE.md](ARCHITECTURE.md), pull the base models, and build the custom Modelfiles.
4. Run `scripts/Start-AI-Stack.ps1` to bring everything up, and `scripts/Stop-AI-Stack.ps1` when you want full GPU/RAM back.

## Upstream projects

My own scripts, Dockerfiles, custom services (`tts-router`, `mcp-tools`, `ollama_vram_guard`), and docs are under the [MIT License](LICENSE). Model weights and third-party software are not bundled and stay under their upstream licenses: Open WebUI, Ollama (`llama.cpp`), ComfyUI, ComfyUI-GGUF, Caddy 2, Docling Serve, SearXNG, Speaches, Piper TTS, Jupyter Server, and SageAttention. The PDF sheet uses STIX Two Text, Barlow, and Fira Code (SIL OFL 1.1).
