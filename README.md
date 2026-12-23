# Local AI Workstation

My personal local AI setup on a Windows 11 desktop with an RTX 4070 SUPER (12 GB VRAM), an i5-14400F, and 32 GB DDR5.

The goal was to run chat, document search, voice calls (German, English, Turkish), image/video generation, web search, and a Python sandbox on one machine without cloud APIs, and still get all my RAM and VRAM back for gaming. Running `Stop-AI-Stack.ps1` unloads Ollama and `llama-server`, stops ComfyUI and Docker, and runs `wsl --shutdown`.

## What runs where

The GPU-heavy stuff runs natively on Windows (CUDA 13.3) so I don't pay WSL2 overhead on 12 GB of VRAM. Everything else runs in 8 Docker containers behind Caddy on port `3000`.

- **Native Windows:**
  - Ollama `0.40.23` (`:11434`) for daily chat models and `bge-m3` embeddings
  - `llama-server` `b13638` (`:8085`) in router mode for `qwen4-35b-a3b` (sleeps back to 0 MiB VRAM after 5 minutes idle)
  - ComfyUI `v0.49.0` (`:8188`) with SageAttention for `Z-Image-Turbo`, `Chroma1-HD`, `Qwen-Image-Edit`, and `Wan 2.2 T2V-A14B MoE + MMAudio`
- **Docker Desktop (WSL2, 8.94 GiB total memory cap across 4 networks):**
  - `caddy` (`:3000` TCP/UDP, TLS 1.3 + HTTP/3) as the only port exposed to the LAN
  - `open-webui` `v0.14.0` (`:8080`, `bge-reranker-v2-m3` pinned to 6 P-cores, BM25 tool search with 6 always-loaded tools)
  - `docling` (`:5001`) for PDF/DOCX to Markdown conversion
  - `speaches` (`:8000`, CPU only) running `faster-whisper-base` INT8 and Kokoro-82M
  - `tts-router` (`:8001`, CPU only) auto-detecting DE/EN/TR across 6 local Piper ONNX voices + Kokoro (17 selectable voices)
  - `searxng` (`:8080`) for local web search
  - `jupyter` (`:8888`, on an `internal: true` network with no internet or host route) for admin Python execution
  - `mcp-tools` (`:8002/mcp`, admin only) exposing 7 workspace/utility tools with DNS/IP checks on web fetches

## Key numbers

Full VRAM breakdowns, trade-offs, and voice timings are in [docs/vram-notes.md](docs/vram-notes.md).

| Workload | Model / engine | VRAM used / free | Measured speed |
| :--- | :--- | ---: | ---: |
| Daily chat + RAG | `gemma4:12b` (16k) + `bge-m3` (Ollama) | `10,837 / 1,161 MiB` | `85.7 tok/s` |
| Live voice chat | `gemma4-voice:e4b` (8k, `think=false`) | `6,224 / 5,774 MiB` | `90–120 tok/s` |
| Long context | `qwen3.5:9b-64k` (64k) + `bge-m3` | `9,537 / 2,461 MiB` | `72.2 tok/s` |
| Heavy reasoning / code | `qwen4-35b-a3b` (16k/32k, `llama-server`) | `11,171 / 827 MiB` (0 idle) | `40–50.5 tok/s` |
| Fast image (default) | `Z-Image-Turbo` (8 steps, `1024x1024`) | ComfyUI (LLMs unloaded) | `~13.6 s` |
| Image edit | `Qwen-Image-Edit` (4-step LoRA) | ComfyUI (PyTorch SDPA fix) | `~49.5 s` |
| Video + audio | `Wan 2.2 T2V-A14B MoE` + `MMAudio 44k v2` (`960x544`, 5s @ 16fps) | ComfyUI (`FreeLatentVRAM`) | `~241 s` |
| Voice round-trip (CPU) | `faster-whisper-base` + `gemma4-voice:e4b` + Piper (`auto`) | `0 MiB` audio VRAM | `~1.6–1.8 s` |

## How VRAM sharing works

Because the i5-14400F has no integrated GPU, Windows and a browser already take ~800–1,050 MiB of the 12,282 MiB card at idle. Two pieces keep backends from colliding:

1. An Open WebUI inlet filter (`vram_arbitrator` in `docker/sync_webui_config.py`) unloads Ollama LLMs when switching to `llama-server` (while keeping `bge-m3` in the ~827 MiB headroom) and unloads `llama-server` when switching back to Ollama.
2. A small ComfyUI custom node (`comfyui/custom_nodes/ollama_vram_guard/__init__.py`) evicts both Ollama and `llama-server` before any image/video job starts, flushes VRAM between the Wan 2.2 High-Noise and Low-Noise experts (`FreeLatentVRAM`), and cleans up after decoding or on errors/cancellations via a `PromptQueue.task_done` hook.

## Repo layout

```text
local-ai-workstation/
├── README.md
├── CHANGELOG.md
├── LICENSE
├── docs/
│   ├── setup.md                # Rebuild steps, env vars, pinned versions, verification checks
│   ├── vram-notes.md           # Measured VRAM budgets, throughput, voice latency & trade-offs
│   └── troubleshooting.md      # Real bugs hit (Qwen-Edit NaNs, Wan 2.2 OOMs, firewall, mobile mic)
├── scripts/
│   ├── Start-AI-Stack.ps1
│   ├── Stop-AI-Stack.ps1
│   └── harden_firewall.ps1
├── llama-server/
│   ├── Start-LlamaServer.ps1
│   └── presets.ini.example
├── ollama/
│   ├── Modelfile.gemma4-voice-e4b
│   ├── Modelfile.qwen35-64k
│   └── Modelfile.qwen3-14b-8k
├── docker/
│   ├── docker-compose.yml
│   ├── sync_webui_config.py
│   ├── .env.example
│   ├── Caddyfile.example
│   ├── searxng/settings.yml.example
│   ├── jupyter/Dockerfile
│   ├── mcp-tools/{Dockerfile, server.py}
│   └── tts-router/{Dockerfile, app.py}
└── comfyui/
    ├── custom_nodes/ollama_vram_guard/__init__.py
    └── workflows/              # z_image_turbo, chroma1_hd, qwen_image_edit, wan22_14b_video
```

## Quick start

See [docs/setup.md](docs/setup.md) for the full rebuild steps, model downloads, and verification commands. The short version:

1. Copy the four `.example` templates (`docker/.env.example`, `docker/Caddyfile.example`, `docker/searxng/settings.yml.example`, `llama-server/presets.ini.example`) and fill in local tokens, LAN IP, and model paths.
2. Adjust `$LanSubnet` in `scripts/harden_firewall.ps1` and run it once as Administrator.
3. Set the `OLLAMA_*` user environment variables from [docs/setup.md](docs/setup.md), pull the base models, and create the custom Modelfiles.
4. Run `scripts/Start-AI-Stack.ps1` to start everything, and `scripts/Stop-AI-Stack.ps1` when you want the GPU and RAM back.
