# VRAM, RAM, and Latency Notes

All numbers below were measured on the actual machine: RTX 4070 SUPER (`12,282 MiB` GDDR6X, `504.2 GB/s`), i5-14400F (6P + 4E, no iGPU), 32 GB DDR5-5600 (locked on the HP OMEN board), Samsung 980 PRO 1 TB NVMe.

## LLM co-residency on 12 GB VRAM

Windows DWM and an open browser already use ~800–1,050 MiB of VRAM because there is no iGPU. With `OLLAMA_FLASH_ATTENTION=1` and `OLLAMA_KV_CACHE_TYPE=q8_0`, `bge-m3:latest` (~799 MiB runtime delta) stays resident alongside the main Ollama chat models so RAG lookups don't trigger a reload.

| Model / pair | Engine & notes | VRAM used / free | Measured speed |
| :--- | :--- | ---: | ---: |
| `gemma4:12b` (16k) + `bge-m3` | Ollama, 100% GPU, vision + audio | `10,837 / 1,161 MiB` | `85.7 tok/s` |
| `gemma4-voice:e4b` (8k) | Ollama, `think=false`, `num_predict=180`, no tools, `keep_alive=30m` | `6,224 / 5,774 MiB` | `90–120 tok/s` |
| `qwen3.5:9b-64k` (64k) + `bge-m3` | Ollama, 100% GPU, `presence_penalty=1.2` | `9,537 / 2,461 MiB` | `72.2 tok/s` |
| `qwen3:14b-8k` (8k) + `bge-m3` | Ollama, 100% GPU (capped at 8k to prevent layer spill) | `11,043 / 955 MiB` | `47.2 tok/s` |
| `gemma4:26b` (16k, alone) | Ollama, Sparse-MoE 26B-A4B (spills ~8.5 GB into DDR5) | `~10.5 GiB + 8.5 GB` | `38.8 tok/s` |
| `qwen4-35b-a3b` (16k / 32k) | `llama-server`, UD-IQ4_XS + 10.7 GB lazy NVMe Engram + MTP (`n-cpu-moe=23/24`) | `11,171 / 827 MiB` (0 idle) | `40–50.5 tok/s` decode, `208.6` prefill |

Trade-offs:
- `gemma4:26b` is noticeably slower because it spills into DDR5; I only use it when I want deeper reasoning without waking `llama-server`.
- `qwen4-35b-a3b` takes ~827 MiB headroom, which is just enough to keep `bge-m3` loaded if RAG is used, and drops back to 0 MiB VRAM after 5 minutes idle.
- `OLLAMA_NUM_PARALLEL=1` avoids duplicating KV caches, so I disabled Open WebUI's automatic title, tag, and follow-up generation; otherwise those background requests queued behind my next chat turn.

## Docker memory caps (8.94 GiB total)

Idle usage sits around ~2.4 GiB; caps prevent any single service from starving the 8 GB WSL2 VM.

| Container | Network(s) | RAM cap / PIDs | Notes |
| :--- | :--- | ---: | :--- |
| `open-webui` | all 4 | `2816m / 512` | `bge-reranker-v2-m3` on 6 P-cores; BM25 tool search (6 core tools) |
| `docling` | `services_net` | `2048m / 512` | `OMP_NUM_THREADS=4`, 180s sync wait for scanned PDFs |
| `speaches` | `services_net` | `1536m / 512` | `faster-whisper-base` INT8 (6 P-cores, TTL 1800s) + Kokoro-82M |
| `jupyter` | `jupyter_sandbox` | `1024m / 256` | `internal: true` (no internet or host route), `cap_drop: ALL` |
| `tts-router` | `services_net` | `896m / 256` | 6 Piper ONNX voices (4 cached, 4 threads), 17 selectable voices |
| `searxng` | `services_net` | `384m / 256` | JSON metasearch, 5 results/query |
| `mcp-tools` | `mcp_net` | `256m / 128` | 7 tools on `/workspace`, `cap_drop: ALL` |
| `caddy` | `edge_net` | `192m / 128` | `:3000` TCP/UDP, `tls internal` |

Total: `9,152 MiB` (`8.94 GiB`).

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

`auto` uses fast local Piper voices (`ramona` DE, `amy` EN, `antalia` TR). `auto_hq` switches to `lila` (DE) and `Kokoro-82M` (`af_heart`, EN) when speed matters less.
