# Technical Architecture & Rebuild Specification (`v3.3`)

Complete engineering specification for rebuilding and verifying the local AI workstation on **Windows 11 + WSL2 + Native CUDA 13.3**. No plaintext secrets, private keys, or personal identifiers are included.

---

## 1. Hardware Platform & Memory Architecture

| Subsystem | Specification | Architectural Implication |
| :--- | :--- | :--- |
| **GPU** | NVIDIA RTX 4070 SUPER (`12,282 MiB` GDDR6X, 504.2 GB/s, 220 W, CUDA 13.3) | 12 GB hard ceiling requires deterministic time-multiplexing between LLM and diffusion pipelines. |
| **CPU** | Intel Core i5-14400F (6 P-Cores + 4 E-Cores, 16 Threads, no iGPU) | Windows DWM + browser consume ~800–1,050 MiB VRAM idle; PyTorch reranking is pinned to `OMP/MKL_NUM_THREADS=6` (P-cores only). |
| **System RAM** | 32 GB DDR5 (dual-channel, 5600–6000 MT/s) | ~65 GB/s real bandwidth (~7.5× slower than GDDR6X); WSL2 is capped at `8 GB RAM / 4 GB Swap`, leaving ~22–24 GB host RAM for Windows, ComfyUI pinned memory, and Sparse-MoE experts. |
| **Storage** | 1 TB NVMe SSD (dedicated AI volume) | Stores Ollama GGUF weights (~43 GB) and ComfyUI weights (~45 GB). |

### Verified VRAM Co-Residency (`FLASH_ATTENTION=1`, `KV_CACHE_TYPE=q8_0`)

At `q8_0` (`1.0625 bytes/element`), `bge-m3:latest` (~799 MiB runtime delta) remains resident on GPU alongside all three daily-driver LLMs:

| Concurrent Model Pair | GGUF Architecture & KV Budget | `ollama ps` | VRAM Used / Free | Rate |
| :--- | :--- | :--- | ---: | ---: |
| `gemma4:12b` (16k) + `bge-m3` | 40 SWA (`1024`) + 8 MQA (`kv=1`) + Vision/Audio; KV ~321 MiB | Both 100% GPU | `10,837 / 1,161 MiB` | `85.7 tok/s` |
| `qwen3.5:9b-64k` (64k) + `bge-m3` | 24 Gated-DeltaNet + 8 Full-Attn (`kv=4`) + 879M Vision; KV 1,088 MiB | Both 100% GPU | `9,537 / 2,461 MiB` | `72.2 tok/s` |
| `qwen3:14b-8k` (8k) + `bge-m3` | 40 Dense-GQA (`kv=8`, 85 KiB/tok → 680 MiB KV @ 8k) | Both 100% GPU | `11,043 / 955 MiB` | `47.2 tok/s` |
| `gemma4:26b` (16k, standalone) | Sparse-MoE 26B-A4B (128 experts, 8 active, 17.44 GiB) | GPU + DDR5 | `~10.5 GiB + 8.5 GB` | `38.8 tok/s` |

---

## 2. Port Matrix & 5-Layer Defense-in-Depth Security

| Service | Port / Proto | Binding | Allowed Sources | Protection Mechanism |
| :--- | :--- | :--- | :--- | :--- |
| **Caddy 2 (Edge)** | `3000/tcp+udp` | `0.0.0.0:3000` | `127.0.0.1` + Private LAN | TLS 1.3 + HTTP/3 + Login; Public/Domain/VPN blocked |
| **Ollama (Host)** | `11434/tcp` | `0.0.0.0:11434` | `127.0.0.1` + WSL2 subnets | Firewall v3.3 blocks LAN, Wi-Fi & VPN (`100.64/10`) |
| **ComfyUI (Host)** | `8188/tcp` | `0.0.0.0:8188` | `127.0.0.1` + WSL2 subnets | Firewall v3.3 blocks LAN, Wi-Fi & VPN (`100.64/10`) |
| **Open WebUI** | `8080/tcp` | Internal (`edge_net`) | `caddy` only | No host port (`expose`), `WEBUI_AUTH=True` |
| **Speaches / TTS / Docling / SearXNG** | `8000 / 8001 / 5001 / 8080` | Internal (`services_net`) | `open-webui` (+ `tts→speaches`) | No host port, isolated from `jupyter` & `mcp-tools` |
| **MCP-Tools v1.1** | `8002/tcp` | Internal (`mcp_net`) | `open-webui` (Admin-only) | `cap_drop: ALL`, DNS/IP-SSRF filter, 2 MB stream cap |
| **Jupyter Sandbox** | `8888/tcp` | Internal (`jupyter_sandbox`) | `open-webui` (Admin-only) | `internal: true` (Air-Gap), 48-hex token, `cap_drop: ALL` |

### Five Security Layers
1. **Reboot-Proof Host Firewall (`scripts/harden_firewall.ps1`):** Disables permissive Windows `Query User` rules for `ollama.exe`, Docker Desktop Backend, and `uv` `python.exe`. Allows dynamic Hyper-V/WSL2 ranges (`172.16.0.0/12`, `192.168.112.0/20`) on virtual interfaces while enforcing higher-priority `Block` rules on physical adapters (`Wired, Wireless`) and non-Docker/VPN ranges.
2. **TLS 1.3 / HTTP/3 Reverse Proxy (`docker/Caddyfile.example`):** Terminates HTTPS with `tls internal`, HSTS, `nosniff`, `SAMEORIGIN`, and `flush_interval -1`. Importing the exported local Root CA enables `getUserMedia()` (microphone) on mobile browsers.
3. **4-Network Micro-Segmentation (`docker/docker-compose.yml`):** `jupyter_sandbox` uses `internal: true` (no default gateway → zero internet egress, zero host access). All 8 services enforce `no-new-privileges:true`, `pids_limit`, memory caps (8.69 GiB total), and SHA256 digest pinning.
4. **RBAC Enforcement (`docker/sync_webui_config.py`):** `ENABLE_SIGNUP=False`. Admin role exclusively holds `code_interpreter` and MCP workspace permissions; standard `user` accounts have `access_grants: []` and `code_interpreter: False`.
5. **Hardened MCP Tool Server (`docker/mcp-tools/server.py`):** `fetch_webpage_text` disables automatic redirects and validates every redirect hop via DNS resolution against `ip.is_global` (blocking loopback, RFC-1918, link-local, IPv4-mapped IPv6, and local router domains), enforces a 2 MB streaming limit, and guards regex/math evaluation against ReDoS and huge exponents.

---

## 3. Docker Stack (8 Services, SHA256-Pinned)

| Service | Pinned Image / Base | Network(s) | Memory / PIDs | Role |
| :--- | :--- | :--- | ---: | :--- |
| `open-webui` | `ghcr.io/open-webui/open-webui@sha256:e395a164...ee5ee6c` | all 4 networks | `2816m / 512` | Web UI + Cross-Encoder Reranker (6P) |
| `docling` | `quay.io/docling-project/docling-serve-cpu@sha256:4613d3fb...648` | `services_net` | `2048m / 512` | PDF/DOCX → Table-Preserving Markdown |
| `speaches` | `ghcr.io/speaches-ai/speaches@sha256:21e3df06...1af53ef8` | `services_net` | `1536m / 512` | Faster-Whisper INT8 + Kokoro-82M (EN) |
| `jupyter` | `local/jupyter-sandbox:1.0` (`python@sha256:5b5fe805...`) | `jupyter_sandbox` | `1024m / 256` | Air-Gapped Python 3.12 Sandbox |
| `tts-router` | `local/tts-router:2.1` (`python@sha256:5b5fe805...`) | `services_net` | `640m / 256` | Auto DE/EN/TR Piper ONNX + Kokoro Router |
| `searxng` | `searxng/searxng@sha256:2c7656ab...b7effcd0` | `services_net` | `384m / 256` | Local JSON Metasearch |
| `mcp-tools` | `local/mcp-tools:1.1` (`python@sha256:5b5fe805...`) | `mcp_net` | `256m / 128` | 7 Workspace & Utility MCP Tools |
| `caddy` | `caddy@sha256:003a9780...61126836f0` | `edge_net` | `192m / 128` | TLS 1.3 / HTTP/3 Reverse Proxy (:3000) |

---

## 4. Native Host Engines (Ollama & ComfyUI)

### Ollama (`0.40.22`) User Environment Variables
```powershell
$vars = @{
  OLLAMA_MODELS            = "D:\AI\ollama\models"
  OLLAMA_FLASH_ATTENTION   = "1"
  OLLAMA_KV_CACHE_TYPE     = "q8_0"
  OLLAMA_GPU_OVERHEAD      = "268435456" # 256 MiB WDDM buffer
  OLLAMA_CONTEXT_LENGTH    = "16384"
  OLLAMA_MAX_LOADED_MODELS = "2"         # Concurrent LLM + bge-m3
  OLLAMA_NUM_PARALLEL      = "1"         # Max single-user VRAM
  OLLAMA_KEEP_ALIVE        = "15m"
  OLLAMA_NOHISTORY         = "1"
}
foreach ($k in $vars.Keys) {
  [Environment]::SetEnvironmentVariable($k, $vars[$k], "User")
}
```
Enable *Expose Ollama to the network* in the Ollama tray settings (`0.0.0.0:11434`, restricted to WSL2 by Firewall v3.3).

### Native ComfyUI (`v0.49.0`) + SageAttention + `ollama_vram_guard`
- **Pinned commits:** `comfyanonymous/ComfyUI @ 08915eed4d82ef3503c78de6613f2e82faa5a8c0`, `city96/ComfyUI-GGUF @ 6ea2651e7df66d7585f6ffee804b20e92fb38b8a`.
- **Environment (`uv` Python 3.12):** `torch==2.14.1+cu130`, `torchvision==0.29.1`, `torchaudio==2.11.0`, `triton-windows==3.9.0.post30`, `sageattention==1.0.6`.
- **Launch flags:** `main.py --listen 0.0.0.0 --port 8188 --reserve-vram 0.4 --use-sage-attention --preview-method none --disable-auto-launch --disable-partner-nodes`.
- **VRAM Guard (`comfyui/custom_nodes/ollama_vram_guard/__init__.py`):** Pre-Prompt eviction (`keep_alive: 0`), `FreeComfyVRAM` post-decode node, `PromptQueue.task_done` fail-safe cleanup, and `GET :8188/vram_guard/status`.

| Pipeline | Relative Path (`ComfyUI\models\`) | Size | Role |
| :--- | :--- | ---: | :--- |
| Image (`Chroma1-HD`) | `unet\Chroma1-HD-Q4_K_M.gguf` | `5,309 MB` | Open Apache-2.0 DiT (CFG 4) |
| Image (`Chroma1-HD`) | `text_encoders\t5xxl_fp8_e4m3fn_scaled.safetensors` | `4,918 MB` | T5-XXL FP8 Encoder |
| Image (`Chroma1-HD`) | `vae\ae.safetensors` | `320 MB` | Flux/Chroma VAE |
| Image Edit | `unet\Qwen_Image_Edit-Q4_K_M.gguf` | `12,461 MB` | Qwen-Image-Edit DiT |
| Image Edit | `loras\Qwen-Image-Edit-Lightning-4steps-V1.0.safetensors` | `1,620 MB` | 4-Step Distillation LoRA |
| Image Edit | `text_encoders\qwen_2.5_vl_7b_fp8_scaled.safetensors` | `8,950 MB` | Qwen2.5-VL 7B Encoder |
| Image Edit | `vae\qwen_image_vae.safetensors` | `242 MB` | Qwen-Image VAE |
| Video (`Wan 2.2`) | `unet\Wan2.2-TI2V-5B-Q6_K.gguf` | `4,017 MB` | TI2V-5B Video DiT |
| Video (`Wan 2.2`) | `text_encoders\umt5_xxl_fp8_e4m3fn_scaled.safetensors` | `6,424 MB` | UMT5-XXL Encoder |
| Video (`Wan 2.2`) | `vae\wan2.2_vae.safetensors` | `1,344 MB` | Wan 2.2 3D-VAE |

---

## 5. Hybrid RAG & Multilingual Audio Pipeline

- **Hybrid RAG:** `Docling Serve` extracts table-preserving Markdown → `character` splitter with `enable_markdown_header_text_splitter=True` (`1200 / 180`) → multi-turn query rewriting → `bge-m3:latest` (GPU) + BM25 (`TOP_K=20`) → `BAAI/bge-reranker-v2-m3` on 6 P-cores (`TOP_K_RERANKER=5`, `threshold=0.18`).
- **Audio Pipeline (`0 MiB` VRAM):** `Speaches` CPU runs `Systran/faster-whisper-small` (INT8) for DE/EN/TR STT and `Kokoro-82M-v1.0-ONNX` for EN TTS; `tts-router` v2.1 auto-detects sentence language (< 1 ms) and routes German (`de_DE-lila_hokuspokus-high`, `de_DE-ramona-low`, `de_DE-thorsten-high`) and Turkish (`tr_TR-antalia-medium`, `tr_TR-fettah-medium`) to local Piper ONNX models.

---

## 6. Objective End-to-End Verification Tests

```powershell
# 1) All 8 containers and 4 networks active:
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Networks}}"

# 2) Jupyter Air-Gap (MUST fail with network error):
docker exec open-webui-jupyter python3 -c "import urllib.request; urllib.request.urlopen('https://example.com',timeout=3)"

# 3) Docker -> Host ComfyUI bridge (MUST return HTTP 200 JSON):
docker exec open-webui python3 -c "import urllib.request; print(urllib.request.urlopen('http://host.docker.internal:8188/vram_guard/status',timeout=4).read().decode())"

# 4) 100% GPU Co-Residency (run gemma4:12b + bge-m3 concurrently -> both MUST report 100% GPU):
ollama ps

# 5) ComfyUI SageAttention active:
Select-String D:\AI\ComfyUI\comfyui.err.log -Pattern "Using sage attention|DynamicVRAM"

# 6) 0-MB Gaming Shutdown (after Stop-AI-Stack.ps1 -> wsl --list --running empty & idle GPU):
wsl --list --running; nvidia-smi
```
