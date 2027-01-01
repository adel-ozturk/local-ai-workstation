# Changelog

## [1.4.1] - 2026-12-27
### Added
- Added root `llms.txt` machine-readable index for AI assistants.

### Fixed
- Kept the full WSL2 NAT pool (`172.16.0.0/12`, `192.168.65.0/24`, `192.168.112.0/20`) in `scripts/harden_firewall.ps1` while pinning Allow rules to active `vEthernet*` interfaces so Docker keeps reaching host backends after reboots.
- Guarded Desktop shortcut paths in `scripts/Uninstall-AI-Stack.ps1` and `scripts/Init-StackConfig.ps1` for headless/empty Desktop environments.
- Improved `docker/tts-router/app.py` multilingual matching, gated scoring on `VOICE_LANGUAGES`, and cached `voices.json` by mtime/size.
- Added UTF-8 fallback decoding for unknown HTTP charsets in `docker/mcp-tools/server.py`.
- Scoped `HF_TOKEN` strictly to `https://huggingface.co/*` via `curl.exe -K -` stdin in `scripts/Install-ModuleAssets.ps1`, unified download planning with disk preflight, and fixed falsy `cuda_version = 0.0` / empty `pytorch_cuda_index` checks.
- Added `<32 GB` RAM gating on `T5` in `scripts/Probe-Hardware.ps1`, preserved existing WebUI port on Day-2 runs in `scripts/Setup-AI-Workstation.ps1`, and added `+2 GiB` iGPU RAM tolerance.
- Extracted shared helpers (`Get-Ipv4Cidr`, `Test-IsOneDrivePath`, `Get-BlockedModuleNames`, `Start-OllamaHost`, `Get-DesktopPath`, `Stop-ComfyUiProcess`) into `scripts/Common.psm1`.
- Logged `llama-server` unload timeouts in `docker/filters/vram_arbitrator.py` and restarted `llama-server` / ComfyUI on `LLAMA_SERVER_API_KEY` rotation.

## [1.4.0] - 2026-12-26
### Added
- Added modular Windows 11 setup Agent Skill (`skills/local-ai-workstation/SKILL.md`, `references/`, `.agents/skills.json`) with a curated catalog of 28 Ollama models, 5 embedding models, 5 ComfyUI pipelines, and 9 Piper voice languages.
- Added deterministic PowerShell setup scripts: `Setup-AI-Workstation.ps1` (`-Phase plan` / `apply -Approved` / `verify` / `diagnose`), `Probe-Hardware.ps1`, `Get-CuratedModels.ps1`, `Install-Prereqs.ps1`, `Init-StackConfig.ps1`, `Install-ModuleAssets.ps1`, `Test-AI-Stack.ps1`, and `Uninstall-AI-Stack.ps1`.
- Added Docker Compose profiles (`rag`, `search`, `voice`, `sandbox`, `lan-https`), `docker/docker-compose.localhost.yml`, `docker/docker-compose.lowram.yml`, and 8 GB-friendly `comfyui/workflows/openwebui_z_image_turbo_gguf_api.json`.
- Added `AGENTS.md`, `CLAUDE.md`, `.github/copilot-instructions.md`, `.cursor/rules/local-ai-workstation.mdc`, and a Windows CI job running PowerShell 5.1 and PowerShell 7 tests.
- Split `-PurgeUserData` out of `Uninstall-AI-Stack.ps1 -PurgeModels` so model cleanup preserves `docker/data/webui.db`.

### Changed
- Made `docker/sync_webui_config.py`, `scripts/Start-AI-Stack.ps1`, `scripts/Stop-AI-Stack.ps1`, `scripts/harden_firewall.ps1`, and `docker/tts-router/app.py` module-aware while keeping full-stack defaults.

## [1.3.0] - 2026-12-25
### Added
- Added `pyproject.toml` with `[project.optional-dependencies]` (`dev`), `.gitattributes`, and `.github/workflows/ci.yml` running `ruff`, `pytest`, PowerShell script tests (`tests/test_scripts.ps1`), fail-fast Docker Compose validation, and privacy checks.
- Added unit test suite (`tests/test_mcp_tools.py`, `tests/test_tts_router.py`, `tests/test_sync_webui_config.py`, `tests/test_vram_arbitrator.py`, `tests/test_vram_guard.py`, `tests/test_repo_invariants.py`, `tests/test_scripts.ps1`) covering SSRF pinning, RE2 search, math evaluation, Piper concurrency, SQLite preset/filter sync, workflow-node contracts, and PowerShell helpers.
- Added `scripts/Common.psm1` to share repo-root resolution, `.env` parsing, secret validation, and per-process scoped environment execution across `Start-AI-Stack.ps1`, `Stop-AI-Stack.ps1`, and `Start-LlamaServer.ps1`.
- Added Docker `healthcheck:` definitions across services, `read_only: true` + `tmpfs` on `mcp-tools` and `tts-router`, and a Mermaid architecture diagram + threat model section in `README.md`.

### Changed
- Replaced hardcoded drive paths and fallback `local-llama-key` defaults with relative Compose mounts, fail-fast required secrets (`WEBUI_SECRET_KEY`, `JUPYTER_TOKEN`, `LLAMA_SERVER_API_KEY`), and per-process secret isolation (ComfyUI and `llama-server` no longer inherit `WEBUI_SECRET_KEY` or `JUPYTER_TOKEN`, and `llama-server` reads `LLAMA_API_KEY` from env instead of `--api-key`).
- Extracted `vram_arbitrator` out of `sync_webui_config.py` into `docker/filters/vram_arbitrator.py`, resolved custom Open WebUI presets via `__model__`, kept `Valves.llama_server_api_key` empty by default so `.env` rotations are not frozen in SQLite, and chained `model_history.parent_id`.
- Switched `mcp-tools` regex search to `google-re2` for guaranteed linear-time matching, made `/app` root-owned read-only (`0555`/`0444`) and `/workspace` owned by `mcpuser`, and only ran BeautifulSoup on HTML/XHTML responses so JSON, XML, and plain text stay intact.
- Moved `ollama_vram_guard` pre-execution LLM eviction off aiohttp's event loop onto ComfyUI's `PromptQueue.get` worker thread and restricted cleanup debouncing to `queue_empty_failsafe`.
- Computed firewall block ranges dynamically from active WSL2 subnets, added non-loopback IPv6 blocks on ports `11434`, `8085`, `8188`, and `3000`, and filtered default inbound rules by executable path in `scripts/harden_firewall.ps1`.
- Removed 1-year `Strict-Transport-Security` under `tls internal` in `docker/Caddyfile.example`, gated `docker compose up --build` behind `-Rebuild`, and added graceful Docker Desktop shutdown polling before force-kill in `Stop-AI-Stack.ps1`.
- Pinned `python:3.12.16-slim-trixie@sha256:...` across custom Dockerfiles, pinned `ComfyUI-MMAudio` commit and exact MMAudio filenames in `docs/setup.md`, and removed retired `gemma4:26b` / `qwen3:14b-8k` references.

### Fixed
- Fixed self-referencing `FROM qwen3.5:9b-64k` in `ollama/Modelfile.qwen35-64k` to `FROM qwen3.5:9b`.
- Eliminated DNS-rebinding TOCTOU and dual-stack IPv6 bridge failures in `docker/mcp-tools/server.py` by ordering validated IPs IPv4-first, pinning the resolved IP with explicit `Host` + TLS SNI per hop, disabling keepalive reuse across hops, and rejecting missing/binary `Content-Type`.
- Fixed `calculate_math` overflow, complex-number, and keyword-argument edge cases, and handled directory targets and `OSError` cleanly in workspace file tools.
- Serialized Piper/espeak-ng synthesis and startup preloading behind `_SYNTH_LOCK` in `docker/tts-router/app.py`, aligned speed bounds to `[0.5, 2.0]`, mapped Speaches errors to HTTP `502`/`504`, and sanitized upstream error bodies.
- Fixed `scripts/Start-AI-Stack.ps1` and `scripts/Stop-AI-Stack.ps1` repo-root resolution when run from `scripts/`, added ComfyUI PID tracking with null-safe `.Trim()`, and made `sync_webui_config.py` idempotent for both model presets and the `vram_arbitrator` filter.

## [1.2.0] - 2026-12-23
### Changed
- Simplified documentation to plain Markdown (`README.md`, `docs/setup.md`, `docs/vram-notes.md`, `docs/troubleshooting.md`, `CHANGELOG.md`) and removed HTML/PDF brochures.
- Replaced `Wan 2.2 TI2V-5B` and removed `NewBie-Image` (`20.01 GB` freed).
- Added dual-expert `Wan 2.2 T2V-A14B` (`Q4_K_M` + LightX2V 6-step LoRAs, `960x544`, 81 frames @ 16 fps) with `FreeLatentVRAM` flushing and `ComfyUI-MMAudio` (`44.1 kHz` AAC, `~241 s` total).
- Updated Ollama version references to `0.40.23`, Docker RAM cap total to `8.94 GiB` (`9,152 MiB`), STT to `faster-whisper-base`, TTS to 6 Piper ONNX / 17 selectable voices, and BM25 always-loaded tools to 6.

## [1.1.0] - 2026-12-23
### Added
- Added `llama-server` `b13638` on port `8085` (WSL2-only, 0 MiB idle VRAM, 5 min sleep) running `qwen4-35b-a3b` / `-32k` (`40–50.5 tok/s` decode, `208.6 tok/s` warm prefill).
- Added `vram_arbitrator` Open WebUI inlet filter for automatic `Ollama <-> llama-server` switching while keeping `bge-m3` in VRAM.
- Added `Z-Image-Turbo` (8-step default), `ModelUsePyTorchAttention` NaN fix for `Qwen-Image-Edit`, and faster CPU voice (`faster-whisper-base` + preloaded Piper voices, `~1.6–1.8 s` round-trip).

## [1.0.0] - 2026-12-16
### Added
- Initial public release: 8-container Docker stack across 4 networks (including `internal: true` Jupyter sandbox), native Ollama + ComfyUI with SageAttention, hybrid RAG (`Docling` + `bge-m3` + `bge-reranker-v2-m3`), local `SearXNG`, 7 MCP tools, and 0-MB gaming shutdown script.
