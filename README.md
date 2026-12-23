# Local AI Workstation

My self-hosted AI setup on a single Windows 11 desktop with an **RTX 4070 SUPER (12 GB VRAM)**, an **i5-14400F**, and **32 GB DDR5**.

I wanted local chat, document RAG, voice calls (German, English, Turkish), image and video generation, web search, and a Python sandbox on one machine without cloud APIs or heavy background processes when I game. Running `Stop-AI-Stack.ps1` unloads Ollama and `llama-server`, stops ComfyUI and Docker, and runs `wsl --shutdown` so GPU memory and RAM go back to idle.

## How the pieces fit together

```mermaid
flowchart TB
    subgraph USER["Clients (Private LAN 192.168.1.0/24)"]
        BROWSER["Desktop · https://localhost:3000\nTLS 1.3 + HTTP/3 | admin (full access)"]
        MOBILE["Phone / LAN · https://192.168.1.100:3000\nTLS 1.3 + Voice | standard user (no host workspace)"]
    end

    subgraph DOCKER["Docker Desktop (WSL2 · 8 containers · 4 bridge networks · 8.94 GiB cap)"]
        subgraph EDGE["edge_net"]
            CADDY["Caddy 2 (:3000 TCP/UDP, 192m)\ntls internal · HSTS · HTTP/3"]
        end

        WEBUI["Open WebUI v0.14.0 (:8080, 2816m)\nOMP/MKL=6 P-cores · BM25 tool search · ChromaDB + bge-reranker-v2-m3"]

        subgraph SVC["services_net"]
            SPEACHES["Speaches CPU (:8000, 1536m, 0 VRAM)\nFaster-Whisper base INT8 (6P, TTL 1800s) + Kokoro-82M"]
            TTS["TTS-Router (:8001, 896m, cap_drop: ALL)\nAuto DE/EN/TR · 6 preloaded Piper ONNX + Kokoro fallback"]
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
        LLAMA["llama-server b13638 (:8085 · WSL2 only · 0 MiB idle)\nRouter mode · qwen4-35b-a3b (MTP + NVMe Engram)"]
        COMFY["ComfyUI v0.49.0 (:8188 · SageAttention · --reserve-vram 0.4)\nZ-Image-Turbo · Chroma1-HD · NewBie-Image · Qwen-Image-Edit · Wan 2.2\nollama_vram_guard + ModelUsePyTorchAttention"]
    end

    subgraph GPU["RTX 4070 SUPER (12,282 MiB GDDR6X · 504.2 GB/s)"]
        VRAM["Chat/RAG: Ollama LLM + bge-m3 OR llama-server qwen4-35b-a3b\nImage/Video: LLMs unloaded + ComfyUI (9.4-11.0 GiB)"]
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
    WEBUI -->|host.docker.internal:8085| LLAMA
    WEBUI -->|host.docker.internal:8188| COMFY
    COMFY -.->|unload| OLLAMA
    COMFY -.->|unload| LLAMA
    OLLAMA --> VRAM
    LLAMA --> VRAM
    COMFY --> VRAM
```

## Design notes

### Fitting LLM, RAG, MoE, and diffusion into 12 GB VRAM
Because the i5-14400F has no iGPU, Windows and the browser already take ~800–1,050 MiB of VRAM at idle. With `OLLAMA_FLASH_ATTENTION=1` and `OLLAMA_KV_CACHE_TYPE=q8_0`, the embedding model (`bge-m3:latest`, ~799 MiB runtime delta) stays loaded on the GPU next to the three main Ollama chat models without constant reloading. For heavier reasoning and coding I also run `llama-server` in router mode on port `8085`, which loads `qwen4-35b-a3b` on demand and sleeps back to 0 MiB VRAM after 5 minutes idle.

| Model / pair | Engine & setup | VRAM used / free | Measured speed |
| :--- | :--- | ---: | ---: |
| `gemma4:12b` (16k) + `bge-m3` | Ollama · 40 SWA (`1024`) + 8 MQA (`kv=1`) + vision/audio | `10,837 / 1,161 MiB` | 85.7 tok/s |
| `gemma4-voice:e4b` (8k) | Ollama · `think=false`, no tool schemas, `keep_alive=30m` | `6,224 / 5,774 MiB` | 90–120 tok/s (0.2–0.5 s warm) |
| `qwen3.5:9b-64k` (64k) + `bge-m3` | Ollama · 24 Gated-DeltaNet + 8 Full-Attn (`kv=4`) + vision | `9,537 / 2,461 MiB` | 72.2 tok/s |
| `qwen3:14b-8k` (8k) + `bge-m3` | Ollama · 40 Dense-GQA (`kv=8`, 680 MiB KV at 8k) | `11,043 / 955 MiB` | 47.2 tok/s |
| `gemma4:26b` (16k, alone) | Ollama · Sparse-MoE 26B-A4B (GPU + DDR5) | `~10.5 GiB + 8.5 GB` | 38.8 tok/s |
| `qwen4-35b-a3b` (16k / 32k) | `llama-server` · UD-IQ4_XS + 10.7 GB Engram + MTP (`n-cpu-moe=23`) | `11,171 / 827 MiB` (0 idle) | 40–50.5 tok/s decode, 208.6 prefill |

In Open WebUI I turned on BM25 tool search (`chat.tool_search.enable=True`) and disabled unused built-in tool schemas on `gemma4-voice:e4b`. Earlier, Open WebUI was attaching over 6,000 tokens of tool definitions to short voice prompts; now only the five core tools stay always loaded for regular chat models.

Image and video jobs can't share 12 GB with a loaded LLM, so `comfyui/custom_nodes/ollama_vram_guard/__init__.py` handles the swap. Before a ComfyUI prompt runs, it unloads both Ollama (`keep_alive: 0`) and `llama-server` (`/models/unload`). After decoding, and in a `PromptQueue.task_done` hook if a job fails or gets cancelled, it frees ComfyUI's VRAM so chat models can load back in.

### ComfyUI workflows and the Qwen-Image-Edit fix
ComfyUI runs natively on Windows with CUDA 13.0, `triton-windows`, and `SageAttention`. On the 4070 SUPER, BF16 attention at `seq=8192` drops from 17.33 ms to 6.75 ms.

In Open WebUI, the models are split into four separate image connections so generation and editing can't overwrite each other's UNet name:
- **`Z-Image-Turbo` (default):** 8 steps with `ConditioningZeroOut`, ~13.6 s for `1024x1024`.
- **`Chroma1-HD`:** 20 steps, CFG 3.5, `min_padding=0`, ~62 s for `1024x1024`.
- **`NewBie-Image Exp0.1`:** 20 steps with `DualCLIPLoader`, ~27.1 s for `1024x1024` illustrations.
- **`Qwen-Image-Edit` (edit-only):** Running Qwen-Image-Edit under global `--use-sage-attention` produced silent NaNs and saved black 3 KB PNGs. I added a small `ModelUsePyTorchAttention` node to `ollama_vram_guard` that switches only that model back to PyTorch SDPA, leaving SageAttention on for everything else. Replacing the redundant second vision-encoder pass at `cfg=1.0` with `ConditioningZeroOut` brought edit runs from ~83 s down to ~49.5 s.
- **`Wan 2.2 TI2V-5B` (video):** 16 steps (`832x480`, 49 frames at 24 fps MP4) with SageAttention.

### Fast CPU-only voice pipeline
Audio never touches VRAM. `speaches` runs `Systran/faster-whisper-base` (INT8, pinned to 6 P-cores with a 30-minute TTL), which cut warm transcription from ~2.1 s (on `small`) down to ~0.9 s and cold loads from ~7.3 s to ~2.0 s.

`docker/tts-router/app.py` preloads three local Piper ONNX voices at startup (`de_DE-ramona-low`, `en_US-amy-medium`, `tr_TR-antalia-medium`) and encodes MP3 with `-b:a 64k -compression_level 0`. Per-turn warm TTS lands around 0.21 s for German, 0.36 s for English, and 0.26 s for Turkish, so a full voice round-trip (`STT -> LLM -> TTS`) takes roughly 1.6–1.8 s. If you prefer higher vocal quality over speed, `auto_hq` switches back to `de_DE-lila_hokuspokus-high` and `Kokoro-82M`.

### Network isolation and security
- **Host firewall (`scripts/harden_firewall.ps1`):** Disables Windows' default `Query User` rules for Ollama, Docker Desktop, `uv` Python, and `llama-server.exe`. Ports `11434`, `8188`, and `8085` only accept traffic from WSL2 subnets (`172.16.0.0/12`, `192.168.112.0/20`) and block physical LAN, Wi-Fi, and VPN ranges.
- **Single HTTPS entry point (`docker/Caddyfile.example`):** Caddy listens on `:3000` with `tls internal`, HSTS, and HTTP/3. Installing the local root CA on my phone lets mobile browsers use the microphone for voice calls.
- **Separate Docker networks (`docker/docker-compose.yml`):** Eight SHA256-pinned containers split across `edge_net`, `services_net`, `mcp_net`, and `jupyter_sandbox`. The Jupyter network uses `internal: true`, so Python code has no internet access and no route to the host. Every container sets `no-new-privileges:true`, a `pids_limit`, and a memory cap (8.94 GiB total).
- **Roles and MCP hardening (`docker/sync_webui_config.py`, `docker/mcp-tools/server.py`):** Signups are off. Standard user accounts can use chat, RAG, voice, and media generation, while Jupyter and MCP tools stay restricted to the admin account. The MCP web-fetch tool disables auto-redirects, resolves DNS on every hop to verify `ip.is_global`, caps responses at 2 MB, and guards regex/math inputs.

## Repository layout

```text
local-ai-workstation/
├── README.md
├── ARCHITECTURE.md                           # Full technical reference, model list & rebuild steps
├── LICENSE                                   # MIT
├── docs/
│   ├── Architecture_and_Operations_Spec.pdf  # 2-page A4 reference sheet
│   └── architecture.mmd
├── scripts/
│   ├── Start-AI-Stack.ps1                    # Starts Ollama, llama-server, Docker, sync & ComfyUI
│   ├── Stop-AI-Stack.ps1                     # Unloads VRAM, stops services & runs wsl --shutdown
│   └── harden_firewall.ps1                   # Windows Firewall rules for WSL2-only host ports
├── llama-server/
│   ├── Start-LlamaServer.ps1                 # Launches llama-server in router mode (:8085)
│   └── presets.ini.example                   # Qwen4-35B-A3B 16k & 32k preset template
├── ollama/
│   ├── Modelfile.gemma4-voice-e4b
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
    └── workflows/                            # Z-Image-Turbo, Chroma1-HD, NewBie, Qwen-Edit, Wan 2.2
```

## Getting started

Full rebuild instructions, pinned commits, and verification commands are in [ARCHITECTURE.md](ARCHITECTURE.md) (and as a 2-page printable A4 sheet in [docs/Architecture_and_Operations_Spec.pdf](docs/Architecture_and_Operations_Spec.pdf)).

1. Copy the four `.example` templates and fill in local values:
   - `docker/.env.example` -> `docker/.env` (`WEBUI_SECRET_KEY` 32 hex, `JUPYTER_TOKEN` 48 hex)
   - `docker/Caddyfile.example` -> `docker/Caddyfile` (your workstation's static LAN IP and hostname)
   - `docker/searxng/settings.yml.example` -> `docker/searxng/settings.yml` (64-hex `secret_key`)
   - `llama-server/presets.ini.example` -> `llama-server/presets.ini` (paths to your local GGUF files)
2. Edit `$LanSubnet` in `scripts/harden_firewall.ps1` to match your LAN and run it once as Administrator.
3. Set the `OLLAMA_*` user environment variables listed in [ARCHITECTURE.md](ARCHITECTURE.md), pull the base models, and build the custom Modelfiles.
4. Run `scripts/Start-AI-Stack.ps1` to bring everything up, and `scripts/Stop-AI-Stack.ps1` when you want full GPU and RAM back.

## Upstream projects

My own scripts, Dockerfiles, custom services (`tts-router`, `mcp-tools`, `ollama_vram_guard`), and docs are under the [MIT License](LICENSE). Model weights and third-party software are not bundled and stay under their upstream licenses: Open WebUI, Ollama, `llama.cpp`, ComfyUI, ComfyUI-GGUF, Caddy 2, Docling Serve, SearXNG, Speaches, Piper TTS, Jupyter Server, and SageAttention. The PDF sheet uses STIX Two Text, Barlow, and Fira Code (SIL OFL 1.1).
