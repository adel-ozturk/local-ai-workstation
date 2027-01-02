# VRAM, RAM, and Latency Notes

> **Note:** Measured by the author on one machine; raw data not recorded. Run `scripts/Measure-Stack.ps1` to capture reproducible JSON benchmark data under `benchmarks/results/`.

Reference hardware (T3, the only tested tier): RTX 4070 SUPER (`12,282 MiB` GDDR6X, `504.2 GB/s`), i5-14400F (6P + 4E, no iGPU), 32 GB DDR5-5600, Samsung 980 PRO 1 TB NVMe. All other tiers (`T0`, `T1`, `T2`, `T4`, `T5`) are experimental.

## LLM co-residency on 12 GB VRAM

Windows DWM and an open browser already use ~800–1,050 MiB of VRAM because there is no iGPU. With `OLLAMA_FLASH_ATTENTION=1` and `OLLAMA_KV_CACHE_TYPE=q8_0`, `bge-m3:latest` (~799 MiB runtime delta) stays resident alongside the main Ollama chat models so RAG lookups don't trigger a reload.

| Model / pair | Engine & notes | VRAM used / free | Measured speed |
| :--- | :--- | ---: | ---: |
| `gemma4:12b` (16k) + `bge-m3` | Ollama, 100% GPU, vision + audio | `10,837 / 1,161 MiB` | `85.7 tok/s` |
| `gemma4-voice:e4b` (8k) | Ollama, `think=false`, `num_predict=180`, no tools, `keep_alive=30m` | `6,224 / 5,774 MiB` | `90–120 tok/s` |
| `qwen3.5:9b-64k` (64k) + `bge-m3` | Ollama, 100% GPU, `presence_penalty=1.2` | `9,537 / 2,461 MiB` | `72.2 tok/s` |
| `qwen4-35b-a3b` (16k / 32k) | `llama-server`, UD-IQ4_XS + 10.7 GB lazy NVMe Engram + MTP (`n-cpu-moe=23/24`) | `11,171 / 827 MiB` (0 idle) | `40–50.5 tok/s` decode, `208.6` prefill |

Trade-offs:
- Previously benchmarked `gemma4:26b` (`38.8 tok/s` with ~8.5 GB DDR5 spill) and `qwen3:14b-8k` (`47.2 tok/s`), then retired both once `qwen4-35b-a3b` on `llama-server` covered heavy reasoning at `40–50.5 tok/s`.
- `qwen4-35b-a3b` takes ~827 MiB headroom, which is just enough to keep `bge-m3` loaded if RAG is used, and drops back to 0 MiB VRAM after 5 minutes idle.
- `OLLAMA_NUM_PARALLEL=1` avoids duplicating KV caches, so I disabled Open WebUI's automatic title, tag, and follow-up generation; otherwise those background requests queued behind my next chat turn.

## Docker per-container memory limits (sum: 9.06 GiB)

Idle usage sits around ~2.4 GiB; per-container limits prevent any single service from starving the 8 GB WSL2 VM. The sum of per-container limits (`9,280 MiB` / `9.06 GiB` across all 9 containers) is **not** a total memory cap — it exceeds the 8 GB VM allocation because not all services peak simultaneously. Use `Setup-AI-Workstation.ps1 -Phase plan` (`Get-MemoryBudget`) to compare enabled container limits against your WSL2 VM and swap.

| Container | Network(s) | RAM limit / PIDs | Notes |
| :--- | :--- | ---: | :--- |
| `open-webui` | all 7 | `2816m / 512` | `bge-reranker-v2-m3` on 6 P-cores (skipped in `LOW_RAM_MODE`); BM25 tool search |
| `docling` | `rag_net` (`internal: true`) | `2048m / 512` | `OMP_NUM_THREADS=4`, 180s sync wait for scanned PDFs |
| `speaches` | `voice_net` (`internal: true`) | `1536m / 512` | `faster-whisper-base` INT8 (6 P-cores, TTL 1800s) + Kokoro-82M |
| `jupyter` | `jupyter_sandbox` (`internal: true`) | `1024m / 256` | Air-gapped Python sandbox, `cap_drop: ALL` |
| `tts-router` | `voice_net` (`internal: true`) | `896m / 256` | `lingua-language-detector` 2.2.0 + Piper ONNX (`MAX_CACHED_PIPER_VOICES=2` in low-RAM mode) |
| `searxng` | `search_net` | `384m / 256` | JSON metasearch, 5 results/query |
| `mcp-web` | `mcp_web_net` | `192m / 128` | 3 web/utility tools, no `/workspace` mount, `cap_drop: ALL` |
| `mcp-workspace` | `mcp_workspace_net` (`internal: true`) | `192m / 128` | 4 `/workspace` file tools, no internet or host route, `cap_drop: ALL` |
| `caddy` | `edge_net` | `192m / 128` | `:3000` TCP/UDP, `tls internal` |

Sum of per-container limits: `9,280 MiB` (`9.06 GiB`).

## ComfyUI image and video timings

SageAttention (`1.0.6` + `triton-windows 3.9.0.post30`) cut BF16 attention at `seq=8192` from `17.33 ms` to `6.75 ms` (2.56x faster) on Ada.

- `Z-Image-Turbo` (default, 8 steps, `1024x1024`): `~13.6 s`
- `Chroma1-HD` (20 steps, CFG 3.5, `1024x1024`): `~62 s`
- `Qwen-Image-Edit` (4-step Lightning LoRA, `1024x1024`): `~49.5 s` (uses PyTorch SDPA override; see [troubleshooting.md](troubleshooting.md))
- `Wan 2.2 T2V-A14B MoE` + `MMAudio 44k v2` (6 steps LightX2V, `960x544`, 81 frames / 5s @ 16 fps + 44.1 kHz AAC): `~241 s` total, leaving `~10.4 GB` VRAM free after cleanup. It's slow (~4 minutes per 5-second clip), which is the main trade-off of running the 14B dual-expert model on a 12 GB card.

## CPU voice latency (0 MiB VRAM)

Audio runs entirely on the CPU so voice calls never evict a loaded LLM.

| Stage | Before (Whisper `small`, tool schemas on) | Now (Whisper `base`, preloaded Piper) |
| :--- | :--- | :--- |
| STT | `2.12 s` warm / `7.28 s` cold | `0.89–0.94 s` warm / `1.98 s` cold |
| LLM (`gemma4-voice:e4b`) | `0.51–0.69 s` (6.3k tool tokens attached) | `0.22–0.61 s` (tools disabled) |
| TTS (`auto`) | `0.95–1.61 s` warm (`4.6 s` cold) | `0.21 s` DE / `0.36 s` EN / `0.26 s` TR |
| Full round-trip | `~3.6–4.3 s` warm (`> 11 s` cold) | `~1.58–1.78 s` warm |

`auto` uses fast local Piper voices (`ramona` DE, `amy` EN, `antalia` TR). `auto_hq` switches to `lila` (DE) and `Kokoro-82M` (`af_heart`, EN) when speed matters less. Language detection uses `lingua-language-detector==2.2.0` with a shared 60-second short-term memory for utterances under 4 letters or near-tie confidence scores (two simultaneous voice users can affect each other on ambiguous one-word chunks).
