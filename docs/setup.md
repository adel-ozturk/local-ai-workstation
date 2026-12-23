# Setup and Rebuild Notes

Everything needed to rebuild this setup from scratch on Windows 11 with a 12 GB NVIDIA GPU.

## 1. Host prerequisites

- Windows 11 with network profile set to **Private** and a static LAN IP on the router.
- NVIDIA driver (`610.88`, CUDA `13.3`). In NVIDIA Control Panel set *CUDA – Sysmem Fallback Policy* to **Prefer No Sysmem Fallback** so models fail fast instead of silently crawling over system RAM.
- WSL2 config at `C:\Users\<USER>\.wslconfig`:

```ini
[wsl2]
memory=8GB
swap=4GB
autoMemoryReclaim=gradual
```

- Install Git for Windows, Docker Desktop (WSL2 backend, autostart disabled), Ollama (`0.40.23`, enable *Expose Ollama to the network* in settings so WSL2 can reach `host.docker.internal:11434`), and `uv`.

## 2. Ollama environment variables and models

Set these in the Windows `User` environment scope, then restart Ollama:

```powershell
$vars = @{
  OLLAMA_MODELS            = "D:\AI\ollama\models"
  OLLAMA_FLASH_ATTENTION   = "1"
  OLLAMA_KV_CACHE_TYPE     = "q8_0"
  OLLAMA_GPU_OVERHEAD      = "268435456"
  OLLAMA_CONTEXT_LENGTH    = "16384"
  OLLAMA_MAX_LOADED_MODELS = "2"
  OLLAMA_NUM_PARALLEL      = "1"
  OLLAMA_KEEP_ALIVE        = "15m"
  OLLAMA_NOHISTORY         = "1"
}
foreach ($k in $vars.Keys) {
  [Environment]::SetEnvironmentVariable($k, $vars[$k], "User")
}
```

Pull the base models and build the custom Modelfiles from `ollama/`:

```powershell
ollama pull gemma4:12b
ollama pull gemma4:e4b
ollama pull gemma4:26b
ollama pull qwen3.5:9b
ollama pull qwen3:14b
ollama pull bge-m3:latest

ollama create gemma4-voice:e4b -f ollama\Modelfile.gemma4-voice-e4b
ollama create qwen3.5:9b-64k -f ollama\Modelfile.qwen35-64k
ollama create qwen3:14b-8k -f ollama\Modelfile.qwen3-14b-8k
```

## 3. `llama-server` router mode

Download `llama.cpp` Windows CUDA build (`b13638`) into `D:\AI\llama-server\`, copy `llama-server/presets.ini.example` to `presets.ini`, and point it at the `Qwen4-35B-A3B` `UD-IQ4_XS` GGUF and `mmproj-F16.gguf` files. `Start-LlamaServer.ps1` launches it on port `8085` with `--models-max 1` and a 300-second idle sleep (`0 MiB` VRAM when idle).

## 4. Native ComfyUI + SageAttention

Pinned commits and Python packages:

```powershell
git clone https://github.com/comfyanonymous/ComfyUI.git D:\AI\ComfyUI
git -C D:\AI\ComfyUI checkout 08915eed4d82ef3503c78de6613f2e82faa5a8c0
git clone https://github.com/city96/ComfyUI-GGUF.git D:\AI\ComfyUI\custom_nodes\ComfyUI-GGUF
git -C D:\AI\ComfyUI\custom_nodes\ComfyUI-GGUF checkout 6ea2651e7df66d7585f6ffee804b20e92fb38b8a

uv venv --python 3.12 D:\AI\ComfyUI\.venv
uv pip install --python D:\AI\ComfyUI\.venv\Scripts\python.exe --index-url https://download.pytorch.org/whl/cu130 torch==2.14.1 torchvision==0.29.1 torchaudio==2.11.0
uv pip install --python D:\AI\ComfyUI\.venv\Scripts\python.exe -r D:\AI\ComfyUI\requirements.txt
uv pip install --python D:\AI\ComfyUI\.venv\Scripts\python.exe -r D:\AI\ComfyUI\custom_nodes\ComfyUI-GGUF\requirements.txt
uv pip install --python D:\AI\ComfyUI\.venv\Scripts\python.exe triton-windows==3.9.0.post30 sageattention==1.0.6
```

Install `ComfyUI-MMAudio` in `custom_nodes/`, copy `comfyui/custom_nodes/ollama_vram_guard/__init__.py` and the 4 workflow JSONs from `comfyui/workflows/`, and place the model weights under `D:\AI\ComfyUI\models\`:

| Pipeline | Relative path under `ComfyUI\models\` | Size |
| :--- | :--- | ---: |
| `Z-Image-Turbo` (default) | `diffusion_models\z_image_turbo_bf16.safetensors` | `11.46 GB` |
| `Z-Image-Turbo` | `text_encoders\qwen_3_4b.safetensors` | `7.49 GB` |
| `Chroma1-HD` | `unet\Chroma1-HD-Q4_K_M.gguf` | `5.18 GB` |
| `Chroma1-HD` | `text_encoders\t5xxl_fp8_e4m3fn_scaled.safetensors` | `4.80 GB` |
| Shared VAE | `vae\ae.safetensors` | `0.31 GB` |
| `Qwen-Image-Edit` | `unet\Qwen_Image_Edit-Q4_K_M.gguf` | `12.17 GB` |
| `Qwen-Image-Edit` | `loras\Qwen-Image-Edit-Lightning-4steps-V1.0.safetensors` | `1.58 GB` |
| `Qwen-Image-Edit` | `text_encoders\qwen_2.5_vl_7b_fp8_scaled.safetensors` | `8.74 GB` |
| `Qwen-Image-Edit` | `vae\qwen_image_vae.safetensors` | `0.24 GB` |
| `Wan 2.2 14B MoE` | `unet\Wan2.2-T2V-A14B-{High,Low}Noise-Q4_K_M.gguf` | `2x 8.99 GB` |
| `Wan 2.2 14B MoE` | `loras\wan2.2_t2v_lightx2v_4steps_lora_v1.1_{high,low}_noise.safetensors` | `2x 1.14 GB` |
| `Wan 2.2 14B MoE` | `text_encoders\umt5_xxl_fp8_e4m3fn_scaled.safetensors` | `6.27 GB` |
| `Wan 2.2 14B MoE` | `vae\wan_2.1_vae.safetensors` | `0.24 GB` |
| `MMAudio 44k v2` | `mmaudio\{mmaudio_large_44k_v2,synchformer,vae_44k,DFN5B-CLIP,bigvgan_generator.pt}` | `~5.22 GB` |

## 5. Docker stack, secrets, and offline caches

Generate random local secrets (never commit `.env`, `Caddyfile`, `searxng/settings.yml`, or `caddy/data/`):

```powershell
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
function New-Hex([int]$n){ $b = New-Object byte[] $n; $rng.GetBytes($b); ([BitConverter]::ToString($b) -replace '-','').ToLower() }
"WEBUI_SECRET_KEY=$(New-Hex 16)`nJUPYTER_TOKEN=$(New-Hex 24)" | Set-Content D:\AI\open-webui\.env -Encoding ASCII
Write-Host "SearXNG secret_key: $(New-Hex 32)"
```

On the very first boot, temporarily set `HF_HUB_OFFLINE=0` and `TRANSFORMERS_OFFLINE=0` in `docker-compose.yml`, start the stack with `docker compose up -d --build`, and pull the CPU audio models:

```powershell
docker exec open-webui-speaches speaches-cli model download Systran/faster-whisper-base
docker exec open-webui-speaches speaches-cli model download speaches-ai/Kokoro-82M-v1.0-ONNX
```

Put the 6 Piper ONNX voices (and their `.onnx.json` files) in `D:\AI\open-webui\tts-router\models\`: `de_DE-lila_hokuspokus-high`, `de_DE-ramona-low`, `de_DE-thorsten-high`, `en_US-amy-medium`, `tr_TR-antalia-medium`, `tr_TR-fettah-medium`.

Create the first admin account at `https://localhost:3000`, run `docker exec open-webui python3 /app/sync_webui_config.py` so `BAAI/bge-reranker-v2-m3` caches locally, then set `HF_HUB_OFFLINE=1` and `TRANSFORMERS_OFFLINE=1` back on.

## 6. Firewall and local root CA

Run `scripts/harden_firewall.ps1` once as Administrator. It disables Windows' default `Query User` rules for `ollama.exe`, Docker Desktop, `uv` Python, and `llama-server.exe`, restricts `:11434`, `:8085`, and `:8188` to WSL2 subnets only, and limits `:3000` to your private LAN subnet.

To avoid certificate warnings and unlock the microphone on mobile browsers, export Caddy's root CA and install it as a trusted root certificate on PC and phone:

```powershell
Copy-Item D:\AI\open-webui\caddy\data\caddy\pki\authorities\local\root.crt D:\AI\open-webui\caddy-root-ca.crt -Force
```

## 7. Quick sanity checks

```powershell
# All 8 containers up on 4 networks
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Networks}}"

# Jupyter air-gap (should fail with a network error)
docker exec open-webui-jupyter python3 -c "import urllib.request; urllib.request.urlopen('https://example.com', timeout=3)"

# Docker -> host bridges (both should return HTTP 200)
docker exec open-webui python3 -c "import urllib.request as u; print(u.urlopen('http://host.docker.internal:8188/vram_guard/status', timeout=4).read().decode())"
docker exec open-webui python3 -c "import urllib.request as u; print(u.urlopen('http://host.docker.internal:8085/health', timeout=4).read().decode())"

# GPU co-residency (gemma4:12b + bge-m3 should both show 100% GPU)
ollama ps

# Idle shutdown check after Stop-AI-Stack.ps1
wsl --list --running; nvidia-smi
```
