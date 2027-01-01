# Changelog

## [1.5.0] - 2027-01-02
### Security
- Locked `code_execution.engine` to `pyodide` (in-browser execution) and cleared `code_execution.jupyter.*` so normal approved users can no longer execute code in the shared Jupyter container or access `/workspace` via `POST /api/v1/utils/code/execute` (the code interpreter stays on Jupyter and is locked to `user.permissions.features.code_interpreter = False`).
- Made `scripts/harden_firewall.ps1` validate all inputs/ranges before touching any rule, replace `AI-Stack:*` (and legacy cleanup) rules atomically with rollback on error, stop disabling Docker Desktop and `uv` Python rules, append disabled rules to `state/disabled-firewall-rules.json`, and made `Setup-AI-Workstation.ps1 -Phase verify` fail (exit 1) when rules remain unpinned after WSL2 starts.
- Eliminated the pre-firewall `0.0.0.0` exposure window: moved Ollama bind/restart out of `scripts/Install-Prereqs.ps1` into `Set-OllamaHostConfig`, reordered `Setup-AI-Workstation.ps1 -Phase apply` to run Firewall -> Bind/Ollama -> Assets, and defaulted host backends (`Ollama`, `llama-server`, `ComfyUI`) to `127.0.0.1` unless Docker loopback is unreachable and host firewall rules are verified.
- Held off `lan-https` (Caddy) and applied `docker/docker-compose.localhost.yml` with localhost-only `CORS_ALLOW_ORIGIN` until at least one admin user exists in `docker/data/webui.db`, preventing first-user admin hijacking on the LAN; restricted exported Caddy CA file ACLs with `icacls`.
- Replaced shared Docker networks with seven per-service networks (`rag_net`, `voice_net`, `mcp_workspace_net`, `jupyter_sandbox` as `internal: true`; `edge_net`, `search_net`, `mcp_web_net` non-internal), added `cap_drop: [ALL]` and `no-new-privileges:true` across services (verified live with Caddy), and added `docker/docker-compose.bootstrap.yml` for one-time offline model warm-up.
- Split `mcp-tools` into `mcp-web` (`MCP_TOOLSET=web`, no `/workspace` mount) and `mcp-workspace` (`MCP_TOOLSET=workspace`, `mcp_workspace_net` internal), hardened SSRF filtering (NAT64/6to4/Teredo, URL/query/credential checks), capped `round()` digits and intermediate integer bit length in math evaluation, defaulted `write_workspace_file` to `overwrite=False`, and registered MCP connections as admin-only with tool permissions enabled.
- Upgraded `skills/local-ai-workstation/references/model-catalog.json` to `schema_version: 3` with 54 pinned revisions, exact byte sizes, and SHA-256 hashes (zero `/resolve/main/` URLs); added `.part` download verification, retry-once, `state/asset-manifest.json`, `-ReplaceMismatched`, and `scripts/maintain/update_catalog_hashes.py`.
- Added Linux x86_64 hash-locked `requirements.txt` (`--require-hashes`) for `mcp-tools`, `tts-router`, and `jupyter`, upgraded `tts-router` to `fastapi>=0.135.0` (`starlette 1.11.2`) to clear 14 Starlette CVEs, added `scripts/maintain/run_pip_audit.py` and `.github/pip-audit-exceptions.json`, pinned GitHub Actions to commit SHAs with `permissions: contents: read`, and added `.github/dependabot.yml`.

### Added
- Added `Backup-StackState` (SQLite online backup API, `icacls`-restricted, retains newest 5) and `Write-ManagedConfigFile` (preserves user edits as `.new` and saves pre-1.5.0 files as `.before-1.5.0`); `Init-StackConfig.ps1` now preserves custom `.env` variables under `# User settings`.
- Added `.dockerignore` files, `Get-BuildContextHash` automatic local image rebuilds in `Start-AI-Stack.ps1`, `state/components.json` pin tracking (`Sync-PinnedGitRepo` and `Update-PinnedLlamaServer` with `.prev` rollback), and `Setup-AI-Workstation.ps1 -Phase upgrade -Approved`.
- Added `SECURITY.md` (including Caddy Root CA removal steps for Windows/iOS/Android), `docs/architecture.md`, `docs/model-licenses.md`, and `docs/upgrade-1.4-to-1.5.md`.
- Added `scripts/Measure-Stack.ps1` (`benchmarks/results/`) for repeatable cold + >=5 warm latency/throughput/VRAM benchmarks.
- Added `Get-MemoryBudget` in `scripts/Common.psm1` wired into `Setup-AI-Workstation.ps1 -Phase plan` and `Init-StackConfig.ps1`, and marked only `T3` (12 GB VRAM, 32 GB RAM) as `tested` (all other tiers `experimental`).
- Added CI build-and-smoke (including Caddy `cap_drop: ALL`), real-container integration (`tests/ci/`), voice benchmark, catalog hash check, forbidden-names check, and PSScriptAnalyzer jobs in `.github/workflows/ci.yml`.

### Changed
- Reworked `Uninstall-AI-Stack.ps1 -PurgeModels` to remove only catalog-listed weights, caches, `.venv`, and stack-tracked Ollama tags via `ollama rm` (recorded in `state/installed-ollama-models.json`), preserving `output/`, `input/`, `user/`, custom LoRAs, and `ollama\models/`.
- Added explicit failure aggregation and exit codes to `Start-AI-Stack.ps1`, exact column-1 Ollama tag matching (`Test-OllamaTagPresent`), Python + `1.1.1.1:443` air-gap checks and `Test-BackendFirewallRules` in `Test-AI-Stack.ps1`, fresh probing + LAN IP drift guard in `Setup-AI-Workstation.ps1`, and fit-filtered `CHAT_MODELS` created publicly on first sync in `Init-StackConfig.ps1` / `sync_webui_config.py`.
- Removed `owned_by == "openai"` from `docker/filters/vram_arbitrator.py` so foreign OpenAI providers do not evict Ollama models; added `llama_model_ids` fallback valve, `comfyui_url`, `busy_policy`, `busy_wait_seconds`, and `GpuBusyError` handling.
- Implemented 3-way merge state in `docker/sync_webui_config.py` (`/app/backend/data/.ai-stack-sync.json`, SHA-256 hashed secrets, `SECURITY_LOCKED_KEYS`, `[KEEP] <key>` logging, user connection/preset preservation, and `--reset-managed`).
- Replaced the word-list language detector in `docker/tts-router/app.py` with `lingua-language-detector==2.2.0` (standard mode, enabled languages only, 60 s shared language memory) and set `MAX_CACHED_PIPER_VOICES=2` in `docker/docker-compose.lowram.yml`.
- Set empty `RAG_RERANKING_MODEL` and `ENABLE_RAG_HYBRID_SEARCH=False` fallback when `LOW_RAM_MODE=true`.
- Updated `skills/local-ai-workstation/references/model-catalog.json` and `docs/model-licenses.md` with live-verified licences on every entry (including correcting Google Gemma 4 from `Gemma` to `Apache-2.0`) and documented ComfyUI honestly as `v0.49.0 + 7 commits (08915ee)`.
- Hardened `scripts/Uninstall-AI-Stack.ps1` and `scripts/Stop-AI-Stack.ps1` with firewall rule restoration verification, `0.0.0.0` block-rule guard, `OLLAMA_*` backup/restore, `.wslconfig.ai-stack-original` + `-RestoreWslConfig`, install-dir-scoped `llama-server.exe` termination, and external Docker container checks.
- Rewrote `README.md` to be concise and removed all private-workspace legacy script/file references across docs, tests, and config.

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
