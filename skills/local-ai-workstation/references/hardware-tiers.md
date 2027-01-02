# Hardware Tiers and Sizing Rules

`scripts/Probe-Hardware.ps1 -Json` computes these recommendations automatically from live `nvidia-smi`, WMI, and disk metrics.

## Effective VRAM Formula

```text
effective_vram_mib = total_vram_mib - max(current_used_mib + 256, dgpu_only ? 1050 : 350)
```

When no active Intel/AMD iGPU drives the display (`has_igpu = false`), Windows DWM and a browser typically consume 800–1,050 MiB of NVIDIA VRAM before any model loads.

## GPU VRAM Tiers

Only **T3 (12 GB VRAM, 32 GB RAM)** is **tested**. All other tiers (`T0`, `T1`, `T2`, `T4`, `T5`) are **experimental**.

| Tier | Status | Nominal VRAM | Default Ollama chat | Embeddings (`rag`) | `OLLAMA_CONTEXT_LENGTH` / `MAX_LOADED` | `heavy-llm` | Allowed ComfyUI (`media`) pipelines |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `T0` | experimental | 0 GB CUDA (CPU-only) | `qwen3:4b` | `nomic-embed-text:latest` | `4096` / `1` | Disabled | Disabled |
| `T1` | experimental | 6 GB | `qwen3.5:4b` | `qwen3-embedding:0.6b` | `8192` / `1` | Disabled | Disabled |
| `T2` | experimental | 8 GB (e.g., RTX 4060/3070) | `gemma4:e4b` (vision+audio) | `bge-m3:latest` | `8192` / `1` (`2` if `effective_vram >= 7600`) | Disabled (requires 12 GB+ VRAM & 32 GB+ RAM) | `z-image-gguf` (Q4_K_M), `chroma` (Q4_K_M); ComfyUI `--lowvram --reserve-vram 0.6` |
| `T3` | **tested** (with 32 GB RAM) | 12 GB | `gemma4:12b` | `bge-m3:latest` | `16384` / `2` | Allowed if >=32 GB RAM (`n-cpu-moe=23/24`) | All 4 (`z-image`, `chroma`, `qwen-edit`, `wan-video` if >=32 GB RAM); `--reserve-vram 0.4` |
| `T4` | experimental | 16 GB | `gemma4:12b` | `bge-m3:latest` | `32768` / `2` | Allowed if >=32 GB RAM (`n-cpu-moe=14/16`) | All 4 (`wan-video` if >=32 GB RAM); `--reserve-vram 0.4` |
| `T5` | experimental | 24+ GB | `gemma4:26b` | `bge-m3:latest` | `32768` / `2` | Allowed (`n-cpu-moe=0/4`) | All 4; `--reserve-vram 0.4` |

## NVIDIA Compute Capability and CUDA Driver Rules

- `compute_cap < 8.0` (GTX 10xx/16xx, RTX 20xx Turing): Do not install `triton-windows` or `sageattention`, omit `--use-sage-attention` (PyTorch SDPA is used instead), and prefer `z-image-gguf` over BF16 `z-image`.
- `compute_cap >= 8.0` and `< 12.0` (RTX 30xx Ampere, RTX 40xx Ada): Enable `--use-sage-attention` with `triton-windows==3.9.0.post30` and `sageattention==1.0.6`.
- `compute_cap >= 12.0` (RTX 50xx Blackwell): Use `cu128`/`cu130` PyTorch wheels and run a quick CUDA + SageAttention smoke test; fall back to PyTorch SDPA if Triton kernels fail on the installed driver.
- Driver CUDA version: `>= 13.0` -> `cu130`; `12.8–12.9` -> `cu128`; `12.4–12.7` -> `cu126`; `< 12.4` -> ask the user to update their NVIDIA driver first.

## System RAM and CPU Thread Sizing

| Host RAM | `.wslconfig` `memory` | `LOW_RAM_MODE` | Heavy CPU-offload workloads (`wan-video`, `heavy-llm`) |
| :--- | :--- | :--- | :--- |
| `< 16 GB` | `3GB` | `true` | Blocked; stick to `core` + `search` |
| `16 GB` | `4GB` | `true` (`docker-compose.lowram.yml`) | Blocked (staging spikes exceed 16 GB RAM) |
| `32 GB` | `8GB` | `false` | Allowed |
| `64+ GB` | `10GB` | `false` | Allowed |

CPU threads are sized automatically from physical cores:
- `RERANKER_THREADS` / `WHISPER_THREADS`: `min(6, max(2, floor(physical_cores * 0.6)))`
- `DOCLING_THREADS` / `PIPER_THREADS`: `min(4, max(2, floor(physical_cores * 0.4)))`

## Dual-Drive Disk Check

Check free space on both `C:` (where Docker Desktop stores `ext4.vhdx` by default; warn if `< 20 GB` free) and the chosen `<AI_ROOT>` drive (where `OLLAMA_MODELS`, `llama-server` GGUFs, and ComfyUI weights live).
