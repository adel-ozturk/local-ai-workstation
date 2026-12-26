# Curated Model Guide (By Hardware Tier and Use Case)

Run `scripts\Get-CuratedModels.ps1 -Tier <T0..T5> -VramGb <gb> -RamGb <ram> -Json` to filter [model-catalog.json](./model-catalog.json) to the exact models that fit the user's machine.

## Hardware Factors Beyond Marketing VRAM

- **Effective VRAM:** When no Intel/AMD iGPU drives the monitor, Windows DWM + a browser use ~800–1,050 MiB of NVIDIA VRAM before any model loads.
- **System RAM & NVMe:** `llama-server` (`qwen4-35b-a3b`) and `Wan 2.2 14B` require >= 32 GB RAM; `qwen4-35b-a3b` also benefits heavily from an NVMe SSD for lazy mmap Engram loading.
- **Open WebUI Tool Calling:** If `search` (SearXNG), `sandbox` (MCP/Jupyter), or `media` (ComfyUI) are enabled, keep at least one tool-capable primary model. Models without native tool calling (`deepseek-r1:*`, `phi4:14b`) work best as a secondary reasoning model.
- **Bring Your Own (BYO):** Any Ollama tag can be passed via `-ChatModels`; verify `size_gb * 1.2 <= effective_vram_gb` for full-GPU speed.

## Curated Ollama Models by Tier

| Tier | General + Vision (Default) | Coding | Reasoning / Math | Fast / Lightweight |
| :--- | :--- | :--- | :--- | :--- |
| `T0` (CPU-only) | `qwen3:4b` (`2.33 GB`), `llama3.2:3b` (`1.88 GB`) | `qwen3:4b`, `phi4-mini:3.8b` (`2.32 GB`) | `qwen3:4b`, `phi4-mini:3.8b` | `llama3.2:3b`, `qwen3.5:2b` (`2.50 GB`, vision) |
| `T1` (6 GB) | `qwen3.5:4b` (`3.10 GB`), `gemma4:e2b` (`4.27 GB`) | `qwen3.5:4b`, `qwen3:4b` | `qwen3:4b`, `phi4-mini:3.8b` | `llama3.2:3b`, `qwen3.5:2b` |
| `T2` (8 GB) | `gemma4:e4b` (`6.13 GB`), `qwen3.5:4b` (`3.10 GB`), `llama3.1:8b` (`4.58 GB`) | `qwen2.5-coder:7b` (`4.36 GB`), `qwen3.5:9b` (`6.10 GB`) | `qwen3:8b` (`4.87 GB`), `deepseek-r1:8b` (`4.87 GB`, no tools) | `qwen3.5:4b`, `qwen3:4b` |
| `T3` (12 GB) | `gemma4:12b` (`7.47 GB`), `qwen3.5:9b` (`6.10 GB`, 64k), `mistral-nemo:12b` (`6.59 GB`) | `qwen2.5-coder:14b` (`8.37 GB`), `qwen3.5:9b` | `qwen3:14b` (`8.64 GB`), `deepseek-r1:14b` (`8.37 GB`, no tools), `phi4:14b` (`8.43 GB`, no tools) | `gemma4:e4b`, `qwen3:8b` |
| `T4` (16 GB) | `gemma4:12b` (`7.47 GB`, 32k), `gpt-oss:20b` (`12.85 GB`, MoE) | `qwen2.5-coder:14b`, `devstral:24b` (`13.35 GB`), `gpt-oss:20b` | `gpt-oss:20b`, `qwen3:14b`, `deepseek-r1:14b` | `gemma4:e4b`, `qwen3:8b` |
| `T5` (24+ GB) | `gemma4:26b` (`17.44 GB`), `qwen3.5:27b` (`16.28 GB`), `gemma4:31b` (`18.99 GB`) | `qwen3-coder:30b` (`17.28 GB`, MoE), `devstral-small-2:24b` (`14.14 GB`), `qwen2.5-coder:32b` (`18.49 GB`) | `qwen3.5:27b`, `deepseek-r1:32b` (`18.49 GB`, no tools), `gpt-oss:20b` | `qwen3:30b` (`17.28 GB`, MoE), `gemma4:12b` |

## Embeddings (`rag`)

| Model | Size | Min VRAM | Best for |
| :--- | ---: | ---: | :--- |
| `nomic-embed-text:latest` | `0.26 GB` | `0 GB` | CPU-only or 6 GB GPUs (lightest) |
| `qwen3-embedding:0.6b` | `0.60 GB` | `0 GB` | Multilingual 32k context on 6–8 GB GPUs |
| `mxbai-embed-large:latest` | `0.62 GB` | `6 GB` | English-only high accuracy |
| `bge-m3:latest` | `1.08 GB` | `8 GB` | Verified multilingual hybrid default (100+ languages) |
| `qwen3-embedding:4b` | `2.33 GB` | `16 GB` | Maximum retrieval accuracy on 16–24+ GB GPUs |

## Voice Languages (`voice`)

`Install-ModuleAssets.ps1` downloads verified Piper ONNX voices for any combination of:
- Automatic per-utterance language detection (`auto` voice): `en` (Amy + Kokoro), `de` (Ramona, Lila, Thorsten), `tr` (Antalia).
- Auto-registered via `voices.json` (select explicitly by voice name in Open WebUI's TTS dropdown): `es` (`davefx`), `fr` (`siwis`), `it` (`paola`), `pl` (`gosia`), `nl` (`pim`), `pt` (`faber`).
