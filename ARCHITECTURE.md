# Technical Architecture & Rebuild Guide (`v1.0`)

Reference notes for rebuilding and verifying this local AI workstation on Windows 11, WSL2, and native CUDA 13.3. All secrets and personal host details are replaced with placeholders.

## 1. Hardware & memory budget

| Component | Spec | Notes |
| :--- | :--- | :--- |
| GPU | RTX 4070 SUPER (`12,282 MiB` GDDR6X, 504.2 GB/s, 220 W, CUDA 13.3) | 12 GB limit requires switching VRAM between Ollama and ComfyUI. |
| CPU | Intel Core i5-14400F (6 P-cores + 4 E-cores, 16 threads, no iGPU) | Windows DWM + browser use ~800–1,050 MiB VRAM at idle; reranking is pinned to `OMP/MKL_NUM_THREADS=6`. |
| RAM | 32 GB DDR5 (dual-channel, 5600–6000 MT/s) | WSL2 is capped at `8 GB RAM / 4 GB Swap`, leaving ~22–24 GB on Windows for ComfyUI pinned memory and MoE layers. |
| Storage | 1 TB NVMe SSD | Holds Ollama weights (~43 GB) and ComfyUI weights (~45 GB). |

### Measured VRAM co-residency (`FLASH_ATTENTION=1`, `KV_CACHE_TYPE=q8_0`)

With 8-bit KV cache (`1.0625 bytes/element`), `bge-m3:latest` (~799 MiB runtime delta) stays on the GPU alongside all three main LLMs:

| Model pair | Architecture and KV cache | `ollama ps` | VRAM used / free | Rate |
| :--- | :--- | :--- | ---: | ---: |
| `gemma4:12b` (16k) + `bge-m3` | 40 SWA (`1024`) + 8 MQA (`kv=1`) + vision/audio; KV ~321 MiB | Both 100% GPU | `10,837 / 1,161 MiB` | `85.7 tok/s` |
| `qwen3.5:9b-64k` (64k) + `bge-m3` | 24 Gated-DeltaNet + 8 Full-Attn (`kv=4`) + 879M vision; KV 1,088 MiB | Both 100% GPU | `9,537 / 2,461 MiB` | `72.2 tok/s` |
| `qwen3:14b-8k` (8k) + `bge-m3` | 40 Dense-GQA (`kv=8`, 85 KiB/tok, 680 MiB KV at 8k) | Both 100% GPU | `11,043 / 955 MiB` | `47.2 tok/s` |
| `gemma4:26b` (16k, alone) | Sparse-MoE 26B-A4B (128 experts, 8 active, 17.44 GiB) | GPU + DDR5 | `~10.5 GiB + 8.5 GB` | `38.8 tok/s` |

## 2. Ports & network security

| Service | Port / proto | Binding | Allowed sources | Controls |
| :--- | :--- | :--- | :--- | :--- |
| Caddy 2 | `3000/tcp+udp` | `0.0.0.0:3000` | `127.0.0.1` + private LAN | TLS 1.3 + HTTP/3 + login; Public/Domain/VPN blocked |
| Ollama (host) | `11434/tcp` | `0.0.0.0:11434` | `127.0.0.1` + WSL2 subnets | Host firewall blocks LAN, Wi-Fi & VPN (`100.64/10`) |
| ComfyUI (host) | `8188/tcp` | `0.0.0.0:8188` | `127.0.0.1` + WSL2 subnets | Host firewall blocks LAN, Wi-Fi & VPN (`100.64/10`) |
| Open WebUI | `8080/tcp` | Internal (`edge_net`) | `caddy` only | No host port (`expose`), `WEBUI_AUTH=True` |
| Speaches / TTS / Docling / SearXNG | `8000 / 8001 / 5001 / 8080` | Internal (`services_net`) | `open-webui` (+ `tts -> speaches`) | No host port, isolated from `jupyter` & `mcp-tools` |
| MCP-Tools | `8002/tcp` | Internal (`mcp_net`) | `open-webui` (admin only) | `cap_drop: ALL`, DNS/IP SSRF check, 2 MB stream cap |
| Jupyter Sandbox | `8888/tcp` | Internal (`jupyter_sandbox`) | `open-webui` (admin only) | `internal: true` (air-gap), 48-hex token, `cap_drop: ALL` |

How the layers work:
1. **Host firewall (`scripts/harden_firewall.ps1`):** Disables permissive Windows `Query User` rules for `ollama.exe`, Docker Desktop Backend, and `uv` `python.exe`. Allows dynamic Hyper-V/WSL2 ranges (`172.16.0.0/12`, `192.168.112.0/20`) on virtual interfaces while blocking physical adapters (`Wired, Wireless`) and non-Docker/VPN ranges.
2. **TLS / HTTP/3 (`docker/Caddyfile.example`):** Terminates HTTPS with `tls internal`, HSTS, `nosniff`, `SAMEORIGIN`, and `flush_interval -1`. Importing the local root CA unlocks `getUserMedia()` (microphone) on mobile browsers.
3. **Container network split (`docker/docker-compose.yml`):** `jupyter_sandbox` uses `internal: true` (no default gateway, so no internet egress and no host route). All 8 services run with `no-new-privileges:true`, `pids_limit`, memory caps (8.69 GiB total), and SHA256 digest pinning.
4. **RBAC (`docker/sync_webui_config.py`):** `ENABLE_SIGNUP=False`. Admin gets `code_interpreter` and MCP workspace access; standard `user` accounts get `access_grants: []` and `code_interpreter: False`.
5. **MCP server (`docker/mcp-tools/server.py`):** `fetch_webpage_text` turns off auto-redirects and checks every redirect hop via DNS against `ip.is_global` (blocking loopback, RFC-1918, link-local, IPv4-mapped IPv6, and local router domains), caps HTTP streams at 2 MB, and limits regex/math inputs against ReDoS and huge exponents.

## 3. Docker services (8 containers, SHA256-pinned)

| Service | Pinned image / base | Network(s) | RAM / PIDs | Role |
| :--- | :--- | :--- | ---: | :--- |
| `open-webui` | `ghcr.io/open-webui/open-webui@sha256:e395a164...ee5ee6c` | all 4 networks | `2816m / 512` | Web UI + Cross-Encoder Reranker (6P) |
| `docling` | `quay.io/docling-project/docling-serve-cpu@sha256:4613d3fb...648` | `services_net` | `2048m / 512` | PDF/DOCX -> Markdown (keeps tables) |
| `speaches` | `ghcr.io/speaches-ai/speaches@sha256:21e3df06...1af53ef8` | `services_net` | `1536m / 512` | Faster-Whisper INT8 + Kokoro-82M (EN) |
| `jupyter` | `local/jupyter-sandbox:1.0` (`python@sha256:5b5fe805...`) | `jupyter_sandbox` | `1024m / 256` | Air-gapped Python 3.12 sandbox |
| `tts-router` | `local/tts-router:2.1` (`python@sha256:5b5fe805...`) | `services_net` | `640m / 256` | Auto DE/EN/TR Piper ONNX + Kokoro router |
| `searxng` | `searxng/searxng@sha256:2c7656ab...b7effcd0` | `services_net` | `384m / 256` | Local JSON metasearch |
| `mcp-tools` | `local/mcp-tools:1.1` (`python@sha256:5b5fe805...`) | `mcp_net` | `256m / 128` | 7 workspace & utility MCP tools |
| `caddy` | `caddy@sha256:003a9780...61126836f0` | `edge_net` | `192m / 128` | TLS 1.3 / HTTP/3 reverse proxy (:3000) |

## 4. Native host services (Ollama & ComfyUI)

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

### Native ComfyUI (`v0.49.0`) + SageAttention + `ollama_vram_guard`
- Pinned commits: `comfyanonymous/ComfyUI @ 08915eed4d82ef3503c78de6613f2e82faa5a8c0`, `city96/ComfyUI-GGUF @ 6ea2651e7df66d7585f6ffee804b20e92fb38b8a`.
- Python environment (`uv`, Python 3.12): `torch==2.14.1+cu130`, `torchvision==0.29.1`, `torchaudio==2.11.0`, `triton-windows==3.9.0.post30`, `sageattention==1.0.6`.
- Launch flags: `main.py --listen 0.0.0.0 --port 8188 --reserve-vram 0.4 --use-sage-attention --preview-method none --disable-auto-launch --disable-partner-nodes`.
- VRAM guard (`comfyui/custom_nodes/ollama_vram_guard/__init__.py`): pre-prompt eviction (`keep_alive: 0`), `FreeComfyVRAM` post-decode node, `PromptQueue.task_done` fail-safe cleanup, and `GET :8188/vram_guard/status`.

| Pipeline | Path under `ComfyUI\models\` | Size | Role |
| :--- | :--- | ---: | :--- |
| Image (`Chroma1-HD`) | `unet\Chroma1-HD-Q4_K_M.gguf` | `5,309 MB` | Open Apache-2.0 DiT (CFG 4) |
| Image (`Chroma1-HD`) | `text_encoders\t5xxl_fp8_e4m3fn_scaled.safetensors` | `4,918 MB` | T5-XXL FP8 encoder |
| Image (`Chroma1-HD`) | `vae\ae.safetensors` | `320 MB` | Flux/Chroma VAE |
| Image Edit | `unet\Qwen_Image_Edit-Q4_K_M.gguf` | `12,461 MB` | Qwen-Image-Edit DiT |
| Image Edit | `loras\Qwen-Image-Edit-Lightning-4steps-V1.0.safetensors` | `1,620 MB` | 4-step distillation LoRA |
| Image Edit | `text_encoders\qwen_2.5_vl_7b_fp8_scaled.safetensors` | `8,950 MB` | Qwen2.5-VL 7B encoder |
| Image Edit | `vae\qwen_image_vae.safetensors` | `242 MB` | Qwen-Image VAE |
| Video (`Wan 2.2`) | `unet\Wan2.2-TI2V-5B-Q6_K.gguf` | `4,017 MB` | TI2V-5B video DiT |
| Video (`Wan 2.2`) | `text_encoders\umt5_xxl_fp8_e4m3fn_scaled.safetensors` | `6,424 MB` | UMT5-XXL encoder |
| Video (`Wan 2.2`) | `vae\wan2.2_vae.safetensors` | `1,344 MB` | Wan 2.2 3D-VAE |

## 5. Hybrid RAG & audio pipeline

- **RAG:** `Docling Serve` converts PDFs/DOCX into Markdown with tables intact. Open WebUI splits with `character` + `enable_markdown_header_text_splitter=True` (`1200 / 180`), rewrites follow-up queries, retrieves top 20 via `bge-m3:latest` (GPU) + BM25, and reranks to top 5 with `BAAI/bge-reranker-v2-m3` on 6 P-cores (`threshold=0.18`).
- **Audio (`0 MiB` VRAM):** `Speaches` CPU runs `Systran/faster-whisper-small` (INT8) for DE/EN/TR transcription and `Kokoro-82M-v1.0-ONNX` for English speech. `tts-router` detects the sentence language in < 1 ms and routes German (`de_DE-lila_hokuspokus-high`, `de_DE-ramona-low`, `de_DE-thorsten-high`) and Turkish (`tr_TR-antalia-medium`, `tr_TR-fettah-medium`) to local Piper ONNX models.

## 6. Verification checks

```powershell
# 1) All 8 containers and 4 networks running
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Networks}}"

# 2) Jupyter air-gap (must fail with a network error)
docker exec open-webui-jupyter python3 -c "import urllib.request; urllib.request.urlopen('https://example.com',timeout=3)"

# 3) Docker -> host ComfyUI bridge (must return HTTP 200 JSON)
docker exec open-webui python3 -c "import urllib.request; print(urllib.request.urlopen('http://host.docker.internal:8188/vram_guard/status',timeout=4).read().decode())"

# 4) 100% GPU co-residency (run gemma4:12b + bge-m3 together -> both must show 100% GPU)
ollama ps

# 5) ComfyUI SageAttention active
Select-String D:\AI\ComfyUI\comfyui.err.log -Pattern "Using sage attention|DynamicVRAM"

# 6) 0-MB idle shutdown (after Stop-AI-Stack.ps1 -> wsl --list --running empty)
wsl --list --running; nvidia-smi
```
