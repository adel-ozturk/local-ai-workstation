# Changelog

## [Unreleased]

### 2026-12-23 – Simplify docs to plain Markdown
- Removed HTML/PDF brochures (`docs-src/`, `assets/`, `DESIGN.md`, `PRODUCT.md`, `DOK-01..03` PDFs, `build-docs.ps1`, `ARCHITECTURE.md`, and `Architecture_and_Operations_Spec.pdf`).
- Consolidated everything into a single Markdown source of truth (`README.md`, `docs/setup.md`, `docs/vram-notes.md`, `docs/troubleshooting.md`, `CHANGELOG.md`) synced directly to `D:\AI-github-export`.
- Updated `AGENTS.md`, `update-docs` skill, `publish-github.ps1`, `verify-truth.ps1`, and `hook-doc-sync.ps1` with plain-prose writing rules and simplified checks.

### 2026-12-23 – Video upgrade (`Wan 2.2 14B MoE + MMAudio 44k v2`) and parity sync (`v1.2`)
- Replaced `Wan 2.2 TI2V-5B` and removed `NewBie-Image` (`20.01 GB` freed).
- Added dual-expert `Wan 2.2 T2V-A14B` (`Q4_K_M` + LightX2V 6-step LoRAs, `960x544`, 81 frames @ 16 fps) with `FreeLatentVRAM` flushing and `ComfyUI-MMAudio` (`44.1 kHz` AAC, `~241 s` total).
- Updated Ollama version references to `0.40.23`, Docker RAM cap total to `8.94 GiB` (`9,152 MiB`), STT to `faster-whisper-base`, TTS to 6 Piper ONNX / 17 selectable voices, and BM25 always-loaded tools to 6.

### 2026-12-23 – `llama-server` router mode (`v1.1`)
- Added `llama-server` `b13638` on port `8085` (WSL2-only, 0 MiB idle VRAM, 5 min sleep) running `qwen4-35b-a3b` / `-32k` (`40–50.5 tok/s` decode, `208.6 tok/s` warm prefill).
- Added `vram_arbitrator` Open WebUI inlet filter for automatic `Ollama <-> llama-server` switching while keeping `bge-m3` in VRAM.
- Added `Z-Image-Turbo` (8-step default), `ModelUsePyTorchAttention` NaN fix for `Qwen-Image-Edit`, and faster CPU voice (`faster-whisper-base` + preloaded Piper voices, `~1.6–1.8 s` round-trip).

### 2026-12-16 – Initial public release (`v1.0`)
- 8-container Docker stack across 4 networks (including `internal: true` Jupyter sandbox), native Ollama + ComfyUI with SageAttention, hybrid RAG (`Docling` + `bge-m3` + `bge-reranker-v2-m3`), local `SearXNG`, 7 MCP tools, and 0-MB gaming shutdown script.
