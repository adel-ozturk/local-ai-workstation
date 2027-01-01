# Local AI Workstation

[![CI](https://github.com/adel-ozturk/local-ai-workstation/actions/workflows/ci.yml/badge.svg)](https://github.com/adel-ozturk/local-ai-workstation/actions/workflows/ci.yml)

Modular, local-first multimodal AI workstation for Windows 11: chat, document RAG, multilingual CPU voice calls, image/video generation, local web search, and isolated Python/MCP sandboxes without cloud APIs. Running `scripts/Stop-AI-Stack.ps1` unloads models, stops ComfyUI and Docker, and shuts down WSL2 to return RAM and VRAM.

## Tested hardware

Only **T3 (12 GB NVIDIA VRAM, 32 GB RAM)** — tested on RTX 4070 SUPER, i5-14400F, 32 GB DDR5, Windows 11 — is **tested**. All other hardware tiers (`T0`, `T1`, `T2`, `T4`, `T5`) are **experimental**.

## AI-assisted setup (skill)

- Paste this repo URL (`https://github.com/adel-ozturk/local-ai-workstation`) into an AI assistant, clone it in a coding agent, or install globally with `npx skills add adel-ozturk/local-ai-workstation`.

> **For AI assistants:** Do not apply `docs/setup.md` verbatim on other hardware. Follow [`skills/local-ai-workstation/SKILL.md`](skills/local-ai-workstation/SKILL.md) (`https://raw.githubusercontent.com/adel-ozturk/local-ai-workstation/main/skills/local-ai-workstation/SKILL.md`). Start read-only with `scripts\Setup-AI-Workstation.ps1 -Phase plan -Json`, present the plan card, and wait for user approval before `-Phase apply ... -Approved` and `-Phase verify`. Note that `-Approved` is a workflow convention an agent can pass itself, **not** a security control. Web-chat assistants without a terminal should use the Phase 0 snippet in `SKILL.md`.

## Quick start

```powershell
# 1. Read-only hardware probe and plan
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan

# 2. Apply after reviewing the plan (firewall runs before Ollama/downloads; LAN stays off until admin exists)
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase apply -Modules core,rag,search,voice -Approved

# 3. Create the first admin account at http://localhost:3000, then verify & lock offline mode
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase verify
```

Start/stop day-to-day with `scripts\Start-AI-Stack.ps1` and `scripts\Stop-AI-Stack.ps1`. See [docs/setup.md](docs/setup.md) for manual rebuild steps and [docs/upgrade-1.4-to-1.5.md](docs/upgrade-1.4-to-1.5.md) for upgrading from v1.4.1.

## Architecture and security summary

- **Native Windows (CUDA):** Ollama (`:11434`), `llama-server` (`:8085`), ComfyUI (`:8188` with `ollama_vram_guard`). Backends bind to `127.0.0.1` when Docker Desktop can reach loopback, or `0.0.0.0` only when `AI-Stack:*` firewall block rules exist.
- **Docker Desktop (9 containers, 7 networks; sum of per-container memory limits: `9.06 GiB`):** `open-webui`, `caddy` (`edge_net`), `searxng` (`search_net`), `mcp-web` (`mcp_web_net`, 3 web/utility tools, no `/workspace`), and 5 `internal: true` services (`docling` on `rag_net`, `speaches` + `tts-router` on `voice_net`, `mcp-workspace` on `mcp_workspace_net` with 4 file tools, `jupyter` on `jupyter_sandbox`).
- **Unclaimed admin protection:** With `lan-https`, Caddy stays off and Open WebUI binds to `127.0.0.1` until an admin account exists in `webui.db`.
- **Verified downloads:** `model-catalog.json` (schema v3) pins commit SHAs, byte sizes, and SHA-256 hashes for all 54 downloadable assets.
- **Config sync:** `docker/sync_webui_config.py` preserves user edits and custom providers via `.ai-stack-sync.json` while keeping security-locked keys enforced.

Read [SECURITY.md](SECURITY.md) for the full threat model, prompt-injection limits, and Caddy Root CA key risks.

## Baseline numbers

*Measured by the author on one machine (T3: RTX 4070 SUPER 12 GB, i5-14400F, 32 GB DDR5); raw data not recorded.* Run `scripts/Measure-Stack.ps1` to record reproducible JSON benchmarks under `benchmarks/results/`.

| Workload | Model / engine | VRAM used / free | Reported speed |
| :--- | :--- | ---: | ---: |
| Daily chat + RAG | `gemma4:12b` (16k) + `bge-m3` | `10,837 / 1,161 MiB` | `85.7 tok/s` |
| Live voice chat | `gemma4-voice:e4b` (8k, `think=false`) | `6,224 / 5,774 MiB` | `90–120 tok/s` |
| Heavy reasoning | `qwen4-35b-a3b` (`llama-server`, 0 idle) | `11,171 / 827 MiB` | `40–50.5 tok/s` |
| Fast image | `Z-Image-Turbo` (8 steps, `1024x1024`) | ComfyUI | `~13.6 s` |
| Video + audio | `Wan 2.2 14B MoE` + `MMAudio` (5s) | ComfyUI | `~241 s` |
| Voice round-trip (CPU) | `faster-whisper-base` + Piper (`lingua`) | `0 MiB` audio VRAM | `~1.6–1.8 s` |

## Limits

- `open-webui`, `searxng`, `mcp-web`, and `caddy` sit on non-internal networks and can reach Windows host backends via `host.docker.internal` (see [SECURITY.md](SECURITY.md)).
- GPU arbitration (`vram_arbitrator` + `ollama_vram_guard`) is best-effort and not a kernel mutex.
- Voice language short-term memory (60s) is shared across requests in `tts-router`.
- Windows 11 + NVIDIA CUDA only for GPU modules; CPU-only (`T0`) is experimental.

## Documentation

- [Architecture & repo layout](docs/architecture.md)
- [Security policy & threat model](SECURITY.md)
- [Manual setup & rebuild guide](docs/setup.md)
- [VRAM, RAM & latency notes](docs/vram-notes.md)
- [Troubleshooting & quirks](docs/troubleshooting.md)
- [Model licences](docs/model-licenses.md)
- [Upgrade guide (v1.4.1 to v1.5.0)](docs/upgrade-1.4-to-1.5.md)
- [Changelog](CHANGELOG.md)

## Tests and linting

```bash
pip install -e ".[dev]"
ruff check docker comfyui tests scripts
pytest -v
pwsh -NoProfile -File tests/test_scripts.ps1
```
