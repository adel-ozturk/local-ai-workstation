# Local AI Workstation

[![CI](https://github.com/adel-ozturk/local-ai-workstation/actions/workflows/ci.yml/badge.svg)](https://github.com/adel-ozturk/local-ai-workstation/actions/workflows/ci.yml)

Personal reference architecture for a local-first multimodal AI workstation on Windows 11 with an RTX 4070 SUPER (12 GB VRAM), an i5-14400F, and 32 GB DDR5.

The goal was to run chat, document search, voice calls (German, English, Turkish), image/video generation, web search, and an isolated Python sandbox on one machine without cloud APIs, and still get all my RAM and VRAM back. Running `Stop-AI-Stack.ps1` unloads Ollama and `llama-server`, stops ComfyUI and Docker, and runs `wsl --shutdown`.

## AI-assisted setup (skill)

Want an AI assistant (Antigravity, Claude Code, Codex, Cursor, Windsurf, Gemini CLI, ChatGPT, or Claude.ai) to adapt and install this stack for your own Windows 11 PC—including 8 GB GPUs, 16 GB RAM hosts, or only the modules you need?

- **Paste this GitHub URL into any AI** (`https://github.com/adel-ozturk/local-ai-workstation`) and ask it to set up the workstation for your PC, or
- **Clone this repo** and open it in your coding agent (`AGENTS.md`, `CLAUDE.md`, and `.agents/skills.json` automatically route agents to `skills/local-ai-workstation/SKILL.md`), or
- **Install the skill globally** (`npx skills add adel-ozturk/local-ai-workstation`) and ask your agent to install the local AI workstation.

> **Instructions for AI assistants reading this page:** Do not follow the manual 12 GB RTX 4070 SUPER steps in `README.md` or `docs/setup.md` verbatim. Fetch and follow [`skills/local-ai-workstation/SKILL.md`](skills/local-ai-workstation/SKILL.md) (raw: `https://raw.githubusercontent.com/adel-ozturk/local-ai-workstation/main/skills/local-ai-workstation/SKILL.md`).
> - **If you have Windows terminal access:** Check that the host is Windows 11, clone this repo (or download `main.zip` if `git` is not installed) into a local non-OneDrive folder (`C:\AI` or `E:\LocalAI`), and run `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan -Json` first. Wait for explicit user approval before running `-Phase apply ... -Approved`, then finish with `-Phase verify`.
> - **If you are a web-chat AI with no local terminal (ChatGPT, Claude.ai, Gemini web):** Follow the *Web-chat (no terminal)* flow in `SKILL.md` Phase 0 — give the user the one-step PowerShell bootstrap + `-Phase plan` command, wait for their pasted output, present the Phase 2 selection card, and emit exact copy-paste commands for `-Phase apply ... -Approved` and `-Phase verify`.

The skill probes your GPU/VRAM/RAM/disk (`Probe-Hardware.ps1`), offers curated model picks by use case (`Get-CuratedModels.ps1`), lets you pick any subset of the 8 modules (`core`, `rag`, `search`, `voice`, `heavy-llm`, `media`, `sandbox`, `lan-https`), and supports Day-2 upgrades and diagnostics.

```mermaid
flowchart LR
  Client["Browser / Phone on LAN"] -->|"HTTPS + HTTP/3 :3000"| Caddy["caddy (edge_net)"]
  Caddy --> WebUI["open-webui (:8080, vram_arbitrator)"]

  subgraph Docker["Docker Desktop / WSL2 (8.94 GiB cap, 4 networks)"]
    WebUI --> Docling["docling (:5001, services_net)"]
    WebUI --> Speaches["speaches (:8000, CPU STT/Kokoro)"]
    WebUI --> TTS["tts-router (:8001, Piper DE/EN/TR)"]
    WebUI --> SearXNG["searxng (:8080, services_net)"]
    WebUI --> MCP["mcp-tools (:8002, mcp_net)"]
    WebUI --> Jupyter["jupyter (:8888, internal: true)"]
  end

  subgraph Host["Windows 11 Host (RTX 4070 SUPER 12 GB)"]
    Ollama["Ollama 0.40.26 (:11434)"]
    Llama["llama-server b13638 (:8085)"]
    Comfy["ComfyUI v0.49.0 (:8188, ollama_vram_guard)"]
  end

  WebUI -->|"WSL2 bridge"| Ollama
  WebUI -->|"WSL2 bridge"| Llama
  WebUI -->|"WSL2 bridge"| Comfy
  Comfy -->|"evict before render"| Ollama
  Comfy -->|"evict before render"| Llama
```

## Engineering highlights

- Sharing 12 GB VRAM across three runtimes without manual switching. Windows plus a browser already consume ~800–1,050 MiB because the i5-14400F has no iGPU. An Open WebUI inlet filter (`docker/filters/vram_arbitrator.py`) evicts Ollama chat models when switching to `llama-server` while keeping `bge-m3` in the ~827 MiB headroom, and unloads `llama-server` when switching back. A ComfyUI custom node (`comfyui/custom_nodes/ollama_vram_guard/__init__.py`) evicts both LLM backends before any image/video job and runs cleanup on a `PromptQueue.task_done` hook so failed or cancelled runs do not leak VRAM.
- Fixing dual-expert OOMs and SageAttention NaNs in ComfyUI. `ModelUsePyTorchAttention` overrides attention back to PyTorch SDPA for `Qwen-Image-Edit` alone while keeping `--use-sage-attention` enabled globally. `FreeLatentVRAM` flushes VRAM between the `Wan 2.2` High-Noise and Low-Noise experts so both 9 GB GGUFs never sit in memory at once.
- Input validation and scoped container networks. `mcp-tools` pins the resolved IP and sends explicit `Host` headers and TLS SNI (`sni_hostname`) per redirect hop with `trust_env=False` to avoid DNS rebinding on web fetches. `jupyter` runs on an `internal: true` network with `cap_drop: ALL` and no internet or host route.
- Sub-2-second voice round-trips on CPU (`0 MiB` audio VRAM). `faster-whisper-base` INT8 and preloaded local Piper ONNX voices sit behind a FastAPI router (`docker/tts-router/app.py`) that detects DE/EN/TR per utterance and falls back to Kokoro-82M when requested.

## Threat model and limitations

- `open-webui` is the single trusted control plane. It attaches to all 4 Docker networks and talks over `host.docker.internal` to unauthenticated local Ollama (`:11434`) and ComfyUI (`:8188`) instances as well as `/workspace`. A compromise of `open-webui` compromises those backends. Non-admin users with `web_search` enabled can still discover Open WebUI's built-in `fetch_url` via BM25 tool search, constrained by `ENABLE_LOCAL_WEB_FETCH=False`, `web.loader.ssl_verification=True`, and `web.search.trust_env=False`, whereas admin sessions default to DNS-pinned `fetch_webpage_text` in `mcp-tools`.
- The 4 Docker networks limit lateral blast radius from the supporting services: `jupyter` has no internet or host route (`internal: true`, `cap_drop: ALL`); `mcp-tools`, `searxng`, `docling`, and `speaches` are kept off `edge_net` and separated by network; only Caddy (`:3000`) is exposed to the LAN.
- Host backends (`:11434`, `:8085`, `:8188`) bind `0.0.0.0` so WSL2 can reach them, relying on `scripts/harden_firewall.ps1` to block physical LAN, Wi-Fi, and VPN interfaces. Re-run the firewall script if Windows resets rules or flips the network profile from Private to Public.
- `vram_arbitrator` and `ollama_vram_guard` assume serialized single-user GPU access; there is no cross-engine mutex if two LAN clients start an LLM chat and a ComfyUI render concurrently. The manual baseline in `docs/setup.md` targets Windows 11 + NVIDIA; use the included Agent Skill (`skills/local-ai-workstation/SKILL.md`) for modular, hardware-adapted Windows 11 installs.

## What runs where

The GPU-heavy stuff runs natively on Windows (CUDA 13.3) so I don't pay WSL2 overhead on 12 GB of VRAM. Everything else runs in 8 Docker containers behind Caddy on port `3000`.

- Native Windows:
  - Ollama `0.40.26` (`:11434`) for daily chat models and `bge-m3` embeddings
  - `llama-server` `b13638` (`:8085`) in router mode for `qwen4-35b-a3b` (sleeps back to 0 MiB VRAM after 5 minutes idle)
  - ComfyUI `v0.49.0` (`:8188`) with SageAttention for `Z-Image-Turbo`, `Chroma1-HD`, `Qwen-Image-Edit`, and `Wan 2.2 T2V-A14B MoE + MMAudio`
- Docker Desktop (WSL2, 8.94 GiB total memory cap across 4 networks):
  - `caddy` (`:3000` TCP/UDP, TLS 1.3 + HTTP/3) as the only port exposed to the LAN
  - `open-webui` `v0.14.0` (`:8080`, `bge-reranker-v2-m3` pinned to 6 P-cores, BM25 tool search with 6 always-loaded tools)
  - `docling` (`:5001`) for PDF/DOCX to Markdown conversion
  - `speaches` (`:8000`, CPU only) running `faster-whisper-base` INT8 and Kokoro-82M
  - `tts-router` (`:8001`, CPU only) auto-detecting DE/EN/TR across 6 local Piper ONNX voices + Kokoro (17 selectable voices)
  - `searxng` (`:8080`) for local web search
  - `jupyter` (`:8888`, on an `internal: true` network with no internet or host route) for admin Python execution
  - `mcp-tools` (`:8002/mcp`, admin only) exposing 7 workspace/utility tools with DNS-pinned SSRF checks on web fetches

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

## Repo layout

```text
local-ai-workstation/
├── README.md
├── llms.txt                    # Machine-readable repo index for AI search and web assistants
├── AGENTS.md                   # Public agent routing pointer -> skills/local-ai-workstation/SKILL.md
├── CLAUDE.md                   # Claude Code routing pointer -> skills/local-ai-workstation/SKILL.md
├── CHANGELOG.md
├── LICENSE
├── .gitattributes
├── .agents/
│   └── skills.json             # Registers skills/ for workspace-clone agents
├── .cursor/rules/local-ai-workstation.mdc
├── .github/
│   ├── copilot-instructions.md
│   └── workflows/ci.yml
├── skills/
│   └── local-ai-workstation/   # Modular, hardware-adaptive Windows setup skill (SKILL.md + references)
├── pyproject.toml
├── docs/
│   ├── setup.md                # Rebuild steps, env vars, pinned versions, verification checks
│   ├── vram-notes.md           # Measured VRAM budgets, throughput, voice latency & trade-offs
│   └── troubleshooting.md      # Real bugs hit (Qwen-Edit NaNs, Wan 2.2 OOMs, firewall, mobile mic)
├── scripts/
│   ├── Common.psm1
│   ├── Setup-AI-Workstation.ps1# Single-command orchestrator (-Phase plan / apply -Approved / verify)
│   ├── Probe-Hardware.ps1      # Read-only JSON GPU/VRAM/RAM/disk/LAN probe
│   ├── Get-CuratedModels.ps1   # Hardware- and role-filtered model recommender (28 Ollama + 5 embed + 9 voice langs)
│   ├── Install-Prereqs.ps1     # Winget prereq installer + Ollama User env setup
│   ├── Init-StackConfig.ps1    # Generates .env, Caddyfile, SearXNG, presets.ini, stack.config.json
│   ├── Install-ModuleAssets.ps1# Resumable Ollama/Piper/llama-server/ComfyUI asset installer
│   ├── Test-AI-Stack.ps1       # Module-aware health check and diagnostic doctor
│   ├── Uninstall-AI-Stack.ps1  # Clean stack teardown (optional -PurgeModels / -PurgeUserData)
│   ├── Start-AI-Stack.ps1
│   ├── Stop-AI-Stack.ps1
│   └── harden_firewall.ps1
├── llama-server/
│   ├── Start-LlamaServer.ps1
│   └── presets.ini.example
├── ollama/
│   ├── Modelfile.gemma4-voice-e2b
│   ├── Modelfile.gemma4-voice-e4b
│   └── Modelfile.qwen35-64k
├── docker/
│   ├── docker-compose.yml
│   ├── docker-compose.localhost.yml
│   ├── docker-compose.lowram.yml
│   ├── sync_webui_config.py
│   ├── filters/vram_arbitrator.py
│   ├── .env.example
│   ├── Caddyfile.example
│   ├── searxng/settings.yml.example
│   ├── jupyter/Dockerfile
│   ├── mcp-tools/{Dockerfile, server.py}
│   └── tts-router/{Dockerfile, app.py}
├── comfyui/
│   ├── custom_nodes/ollama_vram_guard/__init__.py
│   └── workflows/              # z_image_turbo, z_image_turbo_gguf, chroma1_hd, qwen_image_edit, wan22_14b_video
└── tests/
    ├── conftest.py
    ├── test_mcp_tools.py
    ├── test_repo_invariants.py
    ├── test_scripts.ps1
    ├── test_sync_webui_config.py
    ├── test_tts_router.py
    ├── test_vram_arbitrator.py
    └── test_vram_guard.py
```

## Quick start

See [docs/setup.md](docs/setup.md) for the full rebuild steps, model downloads, and verification commands. The short version:

1. Copy the four `.example` templates (`docker/.env.example`, `docker/Caddyfile.example`, `docker/searxng/settings.yml.example`, `llama-server/presets.ini.example`) and fill in local tokens (including `LLAMA_SERVER_API_KEY`), LAN IP, and model paths.
2. Run `scripts/harden_firewall.ps1 -LanSubnet 192.168.1.0/24` once as Administrator (adjusting the CIDR to match your LAN).
3. Set the `OLLAMA_*` user environment variables from [docs/setup.md](docs/setup.md), pull the base models, and create the custom Modelfiles.
4. Run `scripts/Start-AI-Stack.ps1` to start everything, and `scripts/Stop-AI-Stack.ps1` when you want the GPU and RAM back.

## Tests and linting

Unit tests cover `mcp-tools` (path traversal, DNS-pinned SSRF checks, math evaluator, RE2 linear-time search), `tts-router` (DE/EN/TR language detection, voice routing, Piper concurrency lock, API validation), `sync_webui_config` (SQLite upserts, workflow node contracts, RBAC locks, MCP preservation, required secrets), `vram_arbitrator`, `ollama_vram_guard`, PowerShell scripts (`Common.psm1` and CIDR inverter), and repo invariants. No GPU or running containers are required:

```bash
pip install -e ".[dev]"
ruff check docker comfyui tests
pytest -v
pwsh -NoProfile -File tests/test_scripts.ps1
```
