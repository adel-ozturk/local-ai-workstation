# Technical Architecture & Rebuild Guide (`v1.1`)

Reference notes for rebuilding and verifying this local AI workstation on Windows 11, WSL2, and native CUDA 13.3. Secrets and personal host details are replaced with placeholders.

## 1. Hardware & memory budget

| Component | Spec | Notes |
| :--- | :--- | :--- |
| GPU | RTX 4070 SUPER (`12,282 MiB` GDDR6X, 504.2 GB/s, 220 W, CUDA 13.3) | 12 GB limit requires switching VRAM between LLMs and ComfyUI. |
| CPU | Intel Core i5-14400F (6 P-cores + 4 E-cores, 16 threads, no iGPU) | Windows DWM + browser use ~800–1,050 MiB VRAM at idle; reranking and STT are pinned to 6 P-cores. |
| RAM | 32 GB DDR5 (dual-channel, 5600–6000 MT/s) | WSL2 is capped at `8 GB RAM / 4 GB Swap`, leaving ~22–24 GB on Windows for ComfyUI pinned memory and MoE layers. |
| Storage | 1 TB NVMe SSD | Holds Ollama weights, `llama-server` GGUF/Engram files, and ComfyUI weights. |

### Measured VRAM co-residency and throughput (`FLASH_ATTENTION=1`, `KV_CACHE_TYPE=q8_0`)

With 8-bit KV cache (`1.0625 bytes/element`), `bge-m3:latest` (~799 MiB runtime delta) stays on the GPU alongside the three main Ollama chat models. `llama-server` runs in router mode on port `8085` and unloads back to `0 MiB` after 300 s idle.

| Model / pair | Engine & architecture | VRAM used / free | Rate |
| :--- | :--- | ---: | ---: |
| `gemma4:12b` (16k) + `bge-m3` | Ollama · 40 SWA (`1024`) + 8 MQA (`kv=1`) + vision/audio | `10,837 / 1,161 MiB` | `85.7 tok/s` |
| `gemma4-voice:e4b` (8k) | Ollama · `think=false`, `num_predict=180`, `builtin_tools=false` | `6,224 / 5,774 MiB` | `90–120 tok/s` |
| `qwen3.5:9b-64k` (64k) + `bge-m3` | Ollama · 24 Gated-DeltaNet + 8 Full-Attn (`kv=4`) + vision | `9,537 / 2,461 MiB` | `72.2 tok/s` |
| `qwen3:14b-8k` (8k) + `bge-m3` | Ollama · 40 Dense-GQA (`kv=8`, 680 MiB KV at 8k) | `11,043 / 955 MiB` | `47.2 tok/s` |
| `gemma4:26b` (16k, alone) | Ollama · Sparse-MoE 26B-A4B (GPU + DDR5) | `~10.5 GiB + 8.5 GB` | `38.8 tok/s` |
| `qwen4-35b-a3b` (16k / 32k) | `llama-server` · UD-IQ4_XS + 10.7 GB Engram + MTP (`n-cpu-moe=23/24`) | `11,171 / 827 MiB` | `40–50.5 tok/s` decode, `208.6` prefill |

## 2. Ports & network security

| Service | Port / proto | Binding | Allowed sources | Controls |
| :--- | :--- | :--- | :--- | :--- |
| Caddy 2 | `3000/tcp+udp` | `0.0.0.0:3000` | `127.0.0.1` + private LAN | TLS 1.3 + HTTP/3 + login; Public/Domain/VPN blocked |
| Ollama (host) | `11434/tcp` | `0.0.0.0:11434` | `127.0.0.1` + WSL2 subnets | Host firewall blocks LAN, Wi-Fi & VPN (`100.64/10`) |
| `llama-server` (host) | `8085/tcp` | `0.0.0.0:8085` | `127.0.0.1` + WSL2 subnets | Router mode (`--api-key`), host firewall blocks LAN, Wi-Fi & VPN |
| ComfyUI (host) | `8188/tcp` | `0.0.0.0:8188` | `127.0.0.1` + WSL2 subnets | Host firewall blocks LAN, Wi-Fi & VPN (`100.64/10`) |
| Open WebUI | `8080/tcp` | Internal (`edge_net`) | `caddy` only | No host port (`expose`), `WEBUI_AUTH=True` |
| Speaches / TTS / Docling / SearXNG | `8000 / 8001 / 5001 / 8080` | Internal (`services_net`) | `open-webui` (+ `tts -> speaches`) | No host port, isolated from `jupyter` & `mcp-tools` |
| MCP-Tools | `8002/tcp` | Internal (`mcp_net`) | `open-webui` (admin only) | `cap_drop: ALL`, DNS/IP SSRF check, 2 MB stream cap |
| Jupyter Sandbox | `8888/tcp` | Internal (`jupyter_sandbox`) | `open-webui` (admin only) | `internal: true` (air-gap), 48-hex token, `cap_drop: ALL` |

How the layers work:
1. **Host firewall (`scripts/harden_firewall.ps1`):** Disables permissive Windows `Query User` rules for `ollama.exe`, Docker Desktop Backend, `uv` `python.exe`, and `llama-server.exe`. Allows dynamic Hyper-V/WSL2 ranges (`172.16.0.0/12`, `192.168.112.0/20`) on virtual interfaces while blocking physical adapters (`Wired, Wireless`) and non-Docker/VPN ranges on ports `11434`, `8188`, and `8085`.
2. **TLS / HTTP/3 (`docker/Caddyfile.example`):** Terminates HTTPS with `tls internal`, HSTS, `nosniff`, `SAMEORIGIN`, and `flush_interval -1`. Importing the local root CA unlocks `getUserMedia()` (microphone) on mobile browsers.
3. **Container network split (`docker/docker-compose.yml`):** `jupyter_sandbox` uses `internal: true` (no default gateway, so no internet egress and no host route). All 8 services run with `no-new-privileges:true`, `pids_limit`, memory caps (8.94 GiB total), and SHA256 digest pinning.
4. **RBAC (`docker/sync_webui_config.py`):** `ENABLE_SIGNUP=False`. Admin gets `code_interpreter` and MCP workspace access; standard `user` accounts get `access_grants: []` and `code_interpreter: False`.
5. **MCP server (`docker/mcp-tools/server.py`):** `fetch_webpage_text` turns off auto-redirects and checks every redirect hop via DNS against `ip.is_global` (blocking loopback, RFC-1918, link-local, IPv4-mapped IPv6, and local router domains), caps HTTP streams at 2 MB, and limits regex/math inputs against ReDoS and huge exponents.

## 3. Docker services (8 containers, SHA256-pinned)

| Service | Pinned image / base | Network(s) | RAM / PIDs | Role |
| :--- | :--- | :--- | ---: | :--- |
| `open-webui` | `ghcr.io/open-webui/open-webui@sha256:e395a164...ee5ee6c` | all 4 networks | `2816m / 512` | Web UI + Cross-Encoder Reranker (6P) |
| `docling` | `quay.io/docling-project/docling-serve-cpu@sha256:4613d3fb...648` | `services_net` | `2048m / 512` | PDF/DOCX -> Markdown (keeps tables) |
| `speaches` | `ghcr.io/speaches-ai/speaches@sha256:21e3df06...1af53ef8` | `services_net` | `1536m / 512` | Faster-Whisper base INT8 (6P, TTL 1800s) + Kokoro-82M |
| `jupyter` | `local/jupyter-sandbox:1.0` (`python@sha256:5b5fe805...`) | `jupyter_sandbox` | `1024m / 256` | Air-gapped Python 3.12 sandbox |
| `tts-router` | `local/tts-router:2.1` (`python@sha256:5b5fe805...`) | `services_net` | `896m / 256` | Auto DE/EN/TR router (6 Piper ONNX, 4 cached, 4 threads) |
| `searxng` | `searxng/searxng@sha256:2c7656ab...b7effcd0` | `services_net` | `384m / 256` | Local JSON metasearch |
| `mcp-tools` | `local/mcp-tools:1.1` (`python@sha256:5b5fe805...`) | `mcp_net` | `256m / 128` | 7 workspace & utility MCP tools |
| `caddy` | `caddy@sha256:003a9780...61126836f0` | `edge_net` | `192m / 128` | TLS 1.3 / HTTP/3 reverse proxy (:3000) |

## 4. Native host services (Ollama, `llama-server`, ComfyUI)

### Ollama (`0.40.22`) environment variables
```powershell
$vars = @{
  OLLAMA_MODELS            = "D:\AI\ollama\models"
  OLLAMA_FLASH_ATTENTION   = "1"
  OLLAMA_KV_CACHE_TYPE     = "q8_0"
  OLLAMA_GPU_OVERHEAD      = "268435456" # 256 MiB WDDM buffer
  OLLAMA_CONTEXT_LENGTH    = "16384"
  OLLAMA_MAX_LOADED_MODELS = "2"         # LLM + bge-m3 together
  OLLAMA_NUM_PARALLEL      = "1"         # Max single-user VRAM
  OLLAMA_KEEP_ALIVE        = "15m"
  OLLAMA_NOHISTORY         = "1"
}
foreach ($k in $vars.Keys) {
  [Environment]::SetEnvironmentVariable($k, $vars[$k], "User")
}
```
Turn on *Expose Ollama to the network* in the Ollama tray settings (`0.0.0.0:11434`, restricted to WSL2 by the host firewall).

### `llama-server` (`b13638` CUDA router mode)
- Started by `llama-server/Start-LlamaServer.ps1` (called automatically from `scripts/Start-AI-Stack.ps1`) on `0.0.0.0:8085` with `--models-preset presets.ini --models-max 1 --api-key local-llama-key`.
- Open WebUI connects to `http://host.docker.internal:8085/v1` via its OpenAI-compatible local connection (`connection_type: local`, no cloud traffic).
- Copy `llama-server/presets.ini.example` to `llama-server/presets.ini` and update model paths. Defaults include `sleep-idle-seconds = 300` (0 MiB idle VRAM), `flash-attn = on`, `cache-type-k/v = q8_0`, `spec-type = draft-mtp` (`n-max=3`), `override-tensor = per_layer_token_embd=CPU`, and `n-cpu-moe=23` (16k) / `24` (32k).

- **Calibration (RTX 4070 SUPER, i5-14400F, DDR5-5600, PCIe 4.0 NVMe, `UD-IQ4_XS`, 16k):**

  | Configuration | VRAM used / free | Decode |
  | :--- | ---: | ---: |
  | `--moe-cache-fit` (auto) | `11,182 / 816 MiB` | `19.5 tok/s` |
  | `--moe-cache-mib 7800`, `cpu-share 1.0` | `11,396 / 602 MiB` | `36.4 tok/s` |
  | `--n-cpu-moe 22`, `-t 10` | `11,596 / 402 MiB` | `39.7-44.9 tok/s` |
  | **`--n-cpu-moe 23`, `-t 6 -tb 10`, `--cpu-range 0-11`, `--cpu-range-batch 0-15`, MTP `n-max=3`** | **`11,171 / 827 MiB`** | **`40-50.5 tok/s`** (~208 tok/s warm prefill) |

  The static expert split beat the dynamic MoE cache on this machine. At `n-cpu-moe 22` the free VRAM drops to ~400 MiB, which leaves no headroom on Windows.
- **Automatic VRAM switching:** `docker/sync_webui_config.py` installs a global Open WebUI filter (`vram_arbitrator`, `is_global=1`). Before each chat turn it checks the target model. If it is a `llama-server` model, it unloads resident Ollama LLMs (keeping embedding models like `bge-m3`). If it is an Ollama model, it calls `POST /models/unload` on `llama-server`. Tested in both directions inside the `open-webui` container.

### Native ComfyUI (`v0.49.0`) + SageAttention + `ollama_vram_guard`
- Pinned commits: `comfyanonymous/ComfyUI @ 08915eed4d82ef3503c78de6613f2e82faa5a8c0`, `city96/ComfyUI-GGUF @ 6ea2651e7df66d7585f6ffee804b20e92fb38b8a`.
- Python environment (`uv`, Python 3.12): `torch==2.14.1+cu130`, `torchvision==0.29.1`, `torchaudio==2.11.0`, `triton-windows==3.9.0.post30`, `sageattention==1.0.6`.
- Launch flags: `main.py --listen 0.0.0.0 --port 8188 --reserve-vram 0.4 --use-sage-attention --preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata`.
- Custom nodes (`comfyui/custom_nodes/ollama_vram_guard/__init__.py`):
  - Pre-prompt hook unloads both Ollama (`keep_alive: 0`) and `llama-server` (`/models/unload`).
  - `FreeComfyVRAM` post-decode node + `PromptQueue.task_done` fail-safe cleanup + `GET :8188/vram_guard/status`.
  - `ModelUsePyTorchAttention` overrides only `Qwen_Image_Edit` to PyTorch SDPA (fixes silent NaNs / black 3 KB PNGs under SageAttention without turning off SageAttention globally).

| Pipeline | Path under `ComfyUI\models\` | Size | Role |
| :--- | :--- | ---: | :--- |
| Image (`Z-Image-Turbo`, default) | `diffusion_models\z_image_turbo_bf16.safetensors` | `11.46 GB` | 8-step T2I DiT (`~13.6 s` @ 1024²) |
| Image (`Z-Image-Turbo`) | `text_encoders\qwen_3_4b.safetensors` | `7.49 GB` | Qwen3 4B encoder (`type: lumina2`) |
| Image (`Chroma1-HD`) | `unet\Chroma1-HD-Q4_K_M.gguf` | `5.18 GB` | Open Apache-2.0 DiT (20 steps, CFG 3.5) |
| Image (`Chroma1-HD`) | `text_encoders\t5xxl_fp8_e4m3fn_scaled.safetensors` | `4.80 GB` | T5-XXL FP8 encoder |
| Image (`NewBie-Image`) | `diffusion_models\NewBie-Image-Exp0.1-bf16.safetensors` | `6.49 GB` | 20-step illustration DiT (`~27.1 s`) |
| Image (`NewBie-Image`) | `text_encoders\gemma_3_4b_it_bf16.safetensors` + `jina_clip_v2_bf16.safetensors` | `7.23 + 1.04 GB` | Dual CLIP encoder (`type: newbie`) |
| Shared VAE | `vae\ae.safetensors` | `0.31 GB` | Flux/Chroma/Z-Image/NewBie VAE |
| Image Edit (`Qwen-Image-Edit`) | `unet\Qwen_Image_Edit-Q4_K_M.gguf` | `12.17 GB` | Qwen-Image-Edit DiT (`~49.5 s`, edit-only) |
| Image Edit | `loras\Qwen-Image-Edit-Lightning-4steps-V1.0.safetensors` | `1.58 GB` | 4-step distillation LoRA |
| Image Edit | `text_encoders\qwen_2.5_vl_7b_fp8_scaled.safetensors` | `8.74 GB` | Qwen2.5-VL 7B encoder |
| Image Edit | `vae\qwen_image_vae.safetensors` | `0.24 GB` | Qwen-Image VAE |
| Video (`Wan 2.2`) | `unet\Wan2.2-TI2V-5B-Q6_K.gguf` | `3.92 GB` | TI2V-5B video DiT (16 steps) |
| Video (`Wan 2.2`) | `text_encoders\umt5_xxl_fp8_e4m3fn_scaled.safetensors` | `6.27 GB` | UMT5-XXL encoder |
| Video (`Wan 2.2`) | `vae\wan2.2_vae.safetensors` | `1.31 GB` | Wan 2.2 3D-VAE |

Open WebUI uses four separate image connections (`comfyui-zimage`, `comfyui-chroma`, `comfyui-newbie` for `image_generation` only; `comfyui-qwen-edit` for `image_edit` only) so an image-generation model name can't be injected into the edit workflow.

## 5. Hybrid RAG, tool search & audio pipeline

- **RAG:** `Docling Serve` converts PDFs/DOCX into Markdown with tables intact. Open WebUI splits with `character` + `enable_markdown_header_text_splitter=True` (`1200 / 180`), rewrites follow-up queries, retrieves top 20 via `bge-m3:latest` (GPU) + BM25, and reranks to top 5 with `BAAI/bge-reranker-v2-m3` on 6 P-cores (`threshold=0.18`).
- **Tool search:** `chat.tool_search.enable=True` (`bm25`, `defer_builtin_tools=True`) keeps only `generate_image`, `search_web`, `fetch_url`, `calculate_math`, and `get_current_datetime` always loaded, cutting unused schema tokens from every prompt.
- **Audio (`0 MiB` VRAM):** `Speaches` CPU runs `Systran/faster-whisper-base` (INT8, 6 P-cores, `TTL=1800s`, ~0.89–0.94 s warm) for DE/EN/TR transcription. `tts-router` preloads `de_DE-ramona-low`, `en_US-amy-medium`, and `tr_TR-antalia-medium` on startup (fast LAME MP3 `-b:a 64k -compression_level 0`, ~0.21–0.36 s warm). Higher-quality voices (`de_DE-lila_hokuspokus-high`, `de_DE-thorsten-high`, `tr_TR-fettah-medium`, and `Kokoro-82M` EN) remain selectable, including via the `auto_hq` preset.

## 6. Verification checks

```powershell
# 1) All 8 containers and 4 networks running
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Networks}}"

# 2) Jupyter air-gap (must fail with a network error)
docker exec open-webui-jupyter python3 -c "import urllib.request; urllib.request.urlopen('https://example.com',timeout=3)"

# 3) Docker -> host ComfyUI & llama-server bridges (both must return HTTP 200)
docker exec open-webui python3 -c "import urllib.request; print(urllib.request.urlopen('http://host.docker.internal:8188/vram_guard/status',timeout=4).read().decode())"
docker exec open-webui python3 -c "import urllib.request; print(urllib.request.urlopen('http://host.docker.internal:8085/health',timeout=4).read().decode())"

# 4) 100% GPU co-residency (gemma4:12b + bge-m3 together -> both must show 100% GPU)
ollama ps

# 5) ComfyUI SageAttention and custom nodes loaded
Select-String D:\AI\ComfyUI\comfyui.err.log -Pattern "Using sage attention|DynamicVRAM"

# 6) 0-MB idle shutdown (after Stop-AI-Stack.ps1 -> wsl --list --running empty)
wsl --list --running; nvidia-smi
```
