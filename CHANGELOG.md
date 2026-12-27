# Changelog

## [1.4.1] - 2026-12-27
### Added
- Added root `llms.txt` machine-readable index for web-crawling AI assistants and synced it via `publish-github.ps1` / `verify-truth.ps1`.

### Fixed
- Kept the full WSL2 NAT pool (`172.16.0.0/12`, `192.168.65.0/24`, `192.168.112.0/20`) in `harden_firewall.ps1`'s `$wslSubnets` while pinning Allow rules to active `vEthernet*` interfaces, so Docker keeps reaching `:11434`, `:8085`, and `:8188` after `wsl --shutdown` or reboots.
- Guarded `[Environment]::GetFolderPath("Desktop")` in `scripts/Uninstall-AI-Stack.ps1` and `scripts/Init-StackConfig.ps1` so empty/headless Desktop paths skip shortcuts instead of throwing before cleanup finishes.
- Fixed `docker/tts-router/app.py`: Unicode `WORD_RE` (`[^\W\d_]+`) so accented words in `fr/es/pl/pt` match, gated `de/en/tr` scoring on `VOICE_LANGUAGES` so disabled languages cannot hijack `auto`, collapsed `auto`/`auto_hq`/`auto_male` waterfalls into a shared `AUTO_VOICE_PREFS` lookup, removed redundant `_VOICE_LOCK`, and cached `voices.json` by `(MODELS_DIR, st_mtime_ns, st_size)`.
- Caught `LookupError` on unknown HTTP charsets in `docker/mcp-tools/server.py` `fetch_webpage_text`, falling back to UTF-8 replacement decoding.
- Scoped `HF_TOKEN` in `scripts/Install-ModuleAssets.ps1` strictly to `https://huggingface.co/*` and passed it via `curl.exe -K -` stdin instead of CLI arguments; appended safe `COMFYUI_FLAGS` (without `--use-sage-attention`) to `.env` when SageAttention fails and `COMFYUI_FLAGS` is absent; unified planning and disk preflight into one deduplicated plan.
- Verified `ProcessName -like 'python*'` (with port `8188` listener fallback) before stopping ComfyUI on `LLAMA_SERVER_API_KEY` rotation in `Start-KI-Stack.ps1`.
- Added the `<32 GB` RAM gate to `T5` in `scripts/Probe-Hardware.ps1` (blocks `heavy-llm`, drops `qwen-edit`/`wan-video`, picks `gemma4:12b`).
- Prevented `scripts/Setup-AI-Workstation.ps1` from auto-bumping port `3000` to `3001` on Day-2 runs when `stack.config.json` already exists.
- Ignored `probe.json`, `.last_sync_hash`, `.last_fw_sig`, and `.last_llama_key_hash` in `.gitignore`.
- Extracted shared `Get-Ipv4Cidr`, `Test-IsOneDrivePath`, `Get-BlockedModuleNames`, and `Start-OllamaHost` into `scripts/Common.psm1` and replaced duplicated copies across `harden_firewall.ps1`, `Probe-Hardware.ps1`, `Init-StackConfig.ps1`, `Setup-AI-Workstation.ps1`, `Install-Prereqs.ps1`, `Install-ModuleAssets.ps1`, and `Start-KI-Stack.ps1`.
- Fixed `tests/test_vram_guard.py` `FakeQueue` to use `get_current_queue_volatile` and added a `task_done()` fail-safe cleanup test.
- Fixed `scripts/Install-ModuleAssets.ps1` falsy checks on `cuda_version = 0.0` and `pytorch_cuda_index = ""` (so older CUDA `< 12.4` / CPU-only hosts never fall back to `cu130`) and guarded optional `voice_languages`/`comfyui_pipelines` manifest lookups under StrictMode.
- Recorded `pinned=<bool>` in `.last_fw_sig` in `scripts/Setup-AI-Workstation.ps1` so fresh installs detect unpinned firewall rules once WSL2 starts; restarted `open-webui` on Day-2 config hash changes even under `-BootstrapOnline` and restarted `llama-server` on `LLAMA_SERVER_API_KEY` rotation in `Start-KI-Stack.ps1`.
- Scoped `scripts/audit-secrets.ps1` and `scripts/publish-github.ps1` `.env` secret extraction to `KEY|TOKEN|SECRET|PASSWORD` keys (and added `LLAMA_SERVER_API_KEY`/`LLAMA_API_KEY` pattern detection).
- Added `+2 GiB` iGPU RAM tolerance in `scripts/Probe-Hardware.ps1` and `scripts/Get-CuratedModels.ps1`, decimal `memory=` parsing in `scripts/Init-StackConfig.ps1`, and shared `Get-DesktopPath` (try/catch-guarded) + `Stop-ComfyUiProcess` in `scripts/Common.psm1`.
- Fixed `whisper-dictation` reliability bugs (`audio.py` mic failure cleanup, `app.py` VK-first `_normalize_key` + dead import/hotkey config removal, `engine.py` backslash-safe regex replacement, `hud.py` 64-bit `HWND` ctypes signatures), added `whisper-dictation/test_whisper_dictation.py`, logged `llama-server` unload timeouts in `open-webui/filters/vram_arbitrator.py`, and made `tests/conftest.py` and `tests/test_scripts.ps1` portable across both workspaces.

## [1.4.0] - 2026-12-26
### Added
- Added modular Windows setup Agent Skill (`skills/local-ai-workstation/SKILL.md` + `references/{modules.md,hardware-tiers.md,model-guide.md,model-catalog.json,troubleshooting-playbook.md}` + `.agents/skills.json`) with a live-verified catalog of 28 Ollama models, 5 embedding models, and 9 Piper voice languages (`voices.json` auto-generation).
- Added deterministic PowerShell helper scripts: `scripts/Setup-AI-Workstation.ps1` (single-command `-Phase plan` / `-Phase apply -Approved` / `-Phase verify` / `-Phase diagnose` orchestrator), `scripts/Probe-Hardware.ps1`, `scripts/Get-CuratedModels.ps1`, `scripts/Install-Prereqs.ps1`, `scripts/Init-StackConfig.ps1`, `scripts/Install-ModuleAssets.ps1`, `scripts/Test-AI-Stack.ps1`, and `scripts/Uninstall-AI-Stack.ps1`.
- Added public `AGENTS.md`, `CLAUDE.md`, `.github/copilot-instructions.md`, and `.cursor/rules/local-ai-workstation.mdc` discovery pointers, AI warning banner in `docs/setup.md`, GitHub-URL AI instructions in `README.md` + web-chat (no-terminal) zip/plan bootstrap flow in `SKILL.md` Phase 0, `ollama/Modelfile.gemma4-voice-e2b` for 6 GB `T1` voice, and `-ProbeJson` flow from `Probe-Hardware.ps1` through `Install-Prereqs.ps1`, `Init-StackConfig.ps1` (with automatic probe fallback), and `Install-ModuleAssets.ps1` (requiring `stack.config.json` when no explicit `-Modules`/`-Tier` are passed).
- Hardened CI by moving PowerShell script tests to a dedicated `windows-latest` job (running both Windows PowerShell 5.1 and PowerShell 7), guarded `Update-SessionPath` against unset platform env vars, excluded BF16 `z-image` on Turing GPUs (`CC < 8.0`) in `Get-CuratedModels.ps1`, and added `comfyui.pid` cleanup when `media` is disabled in `Start-AI-Stack.ps1`.
- Fixed 5 critical audit findings and follow-up hardening: parsed `blocked_modules` PSCustomObject/hashtable keys in `Init-StackConfig.ps1` and `Setup-AI-Workstation.ps1` (fixing the real `Probe-Hardware.ps1` schema), split `-PurgeUserData` out of `Uninstall-AI-Stack.ps1 -PurgeModels` so user `webui.db` is never wiped by a model purge, scoped `harden_firewall.ps1` WSL2 Allow rules to active `vEthernet*` interfaces/CIDRs + `RemoteAccess` blocks (closing `172.16.0.0/12` VPN bypass), aligned offline RAG reranker caching (`cache/embedding/models`) and non-root `docling-cache` mount (`/docling-cache`), and fixed `C:\AI` combined disk preflight math in `Install-ModuleAssets.ps1`.
- Fixed high/medium audit findings: removed hardcoded local drive-path example leaks, fixed dead `ollama.models` tool-calling validation in `Init-StackConfig.ps1`, added `/health` wait after Day-2 `open-webui` restart and ComfyUI restart on `LLAMA_SERVER_API_KEY` rotation in `Start-AI-Stack.ps1`, fixed `Setup-AI-Workstation.ps1` WSL pause handling / firewall-signature updates / UAC cancel catch, tuned T2 (8 GB VRAM) to `8192` context / `1` loaded model, tightened `docker-compose.lowram.yml` caps, added `cap_drop`/`read_only`/`healthcheck` to `caddy`/`jupyter` (with UID 1000 `/home/jupyter` tmpfs ownership), piped `Test-AI-Stack.ps1` SQLite checks via `docker exec -i` (immune to PowerShell 5.1 native-command quote stripping), guarded `whisper-dictation` against unarbitrated cold Ollama loads, skipped `vram_arbitrator` eviction when `llama-server` is unreachable + raised eviction poll to 6 s, added bilingual `fr/es/it/pl/nl/pt` detection + startup preloading in `tts-router`, restricted `mcp-tools` ports to `80/443/8080/8443` + `TZ` default (returning resolved timezone name), expanded `verify-truth.ps1` and `hook-doc-sync.ps1`, and added `unload_all_llama_server_models()` to `UnloadOllamaVRAM`.
- Fixed `Get-CuratedModels.ps1` nominal VRAM rounding (`12282 MiB` / `8188 MiB`) + `-ProbeJson` auto-load, `tts-router` non-DE/EN/TR default `auto` voice routing, pure .NET RAM/LAN/port fallbacks in `Probe-Hardware.ps1`/`Start-AI-Stack.ps1`, Day-2 config preservation in `Init-StackConfig.ps1`, ComfyUI `.venv_deps_installed` resume marker + auto-stripping `--use-sage-attention` on fallback, `winget` already-installed handling, `Start-AI-Stack.ps1 -BootstrapOnline` timeouts/non-zero exit, `<16 GB` RAM gating across all tiers, and `harden_firewall.ps1 -SetInterfacePrivate`.
- Added persistent `HF_HOME=/app/backend/data/cache/huggingface` on `open-webui`, shared `Update-SessionPath` in `scripts/Common.psm1` (including `WinGet\Links`), 3-layer Day-2 precedence + OneDrive/`blocked_modules`/non-tool-model guardrails in `Init-StackConfig.ps1`, sandbox-safe `Probe-Hardware.ps1`/`Stop-AI-Stack.ps1`, `tts-router` `auto_hq`/`auto_male` non-DE/EN/TR installed-voice routing + single-voice `auto*` hiding + non-sticky negative cache, `Install-Prereqs.ps1` WSL2/Docker checkpoints (PowerShell 5.1 stderr-safe), `Install-ModuleAssets.ps1` stderr-safe SageAttention fallback, `Start-AI-Stack.ps1` Linux-container check + Day-2 config-hash restart, and `Test-AI-Stack.ps1 -Strict`.
- Added Docker Compose profiles (`rag`, `search`, `voice`, `sandbox`, `lan-https`), `docker/docker-compose.localhost.yml`, `docker/docker-compose.lowram.yml`, and 8 GB-friendly `comfyui/workflows/openwebui_z_image_turbo_gguf_api.json`.

### Changed
- Made `docker/sync_webui_config.py`, `scripts/Start-AI-Stack.ps1`, `scripts/Stop-AI-Stack.ps1`, `scripts/harden_firewall.ps1`, and `docker/tts-router/app.py` module-aware while preserving full-stack defaults (`-BootstrapOnline`, `-LocalhostOnly`, `-TrustRootCaPath`, `-ForceWslShutdown`, dynamic Piper voice filtering, and optional `voices.json` sidecar).
- Expanded `tests/` and `.github/workflows/ci.yml` to cover modular config sync, TTS voice filtering, skill/catalog invariants, hardware tier sizing, `.wslconfig` merge, and Compose override validation.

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
