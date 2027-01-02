# Setup and Rebuild Notes

> **Note for AI assistants and other hardware:** This document is the manual baseline for the reference **12 GB RTX 4070 SUPER** rig (`CUDA 13.3`, `32 GB RAM`). Do **not** run these steps verbatim on other GPUs or RAM sizes — run `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan -Json` and follow [skills/local-ai-workstation/SKILL.md](../skills/local-ai-workstation/SKILL.md) instead.

Everything needed to rebuild this setup from scratch on Windows 11 with a 12 GB NVIDIA GPU.

## 1. Host prerequisites

- Windows 11 with network profile set to Private and a static LAN IP on the router.
- NVIDIA driver (`610.88`, CUDA `13.3`). In NVIDIA Control Panel set *CUDA – Sysmem Fallback Policy* to *Prefer No Sysmem Fallback* so models fail fast instead of silently crawling over system RAM.
- WSL2 config at `C:\Users\<USER>\.wslconfig`:

```ini
[wsl2]
memory=8GB
swap=4GB
autoMemoryReclaim=gradual
```

- Install Git for Windows, Docker Desktop (WSL2 backend, autostart disabled), Ollama (`0.40.26`, enable *Expose Ollama to the network* in settings so WSL2 can reach `host.docker.internal:11434`), and `uv`.

## 2. Ollama environment variables and models

Set these in the Windows `User` environment scope (replace `<AI_ROOT>` with your install directory and `<BACKEND_BIND>` with `127.0.0.1` or `0.0.0.0` per `Get-BackendBindAddress` — only use `0.0.0.0` after `harden_firewall.ps1` has been applied), then restart Ollama:

```powershell
$Root = "<AI_ROOT>"
$vars = @{
  OLLAMA_HOST              = "<BACKEND_BIND>:11434"
  OLLAMA_MODELS            = "$Root\ollama\models"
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

Pull the active base models and build the custom Modelfiles from `ollama/`:

```powershell
ollama pull gemma4:12b
ollama pull gemma4:e4b
ollama pull qwen3.5:9b
ollama pull bge-m3:latest

ollama create gemma4-voice:e4b -f ollama\Modelfile.gemma4-voice-e4b
ollama create qwen3.5:9b-64k -f ollama\Modelfile.qwen35-64k
```

## 3. `llama-server` router mode

Download `llama.cpp` Windows CUDA build (`b13638`) into `llama-server\`, copy `llama-server/presets.ini.example` to `presets.ini`, and point it at the `Qwen4-35B-A3B` `UD-IQ4_XS` GGUF and `mmproj-F16.gguf` files. `Start-LlamaServer.ps1` resolves its directory via `scripts/Common.psm1`, reads the API key from `-ApiKey` or `$env:LLAMA_SERVER_API_KEY`, passes it via the `LLAMA_API_KEY` environment variable (never on the command line), and launches port `8085` with `--models-max 1` and a 300-second idle sleep (`0 MiB` VRAM when idle).

## 4. Native ComfyUI + SageAttention

Pinned commits (`ComfyUI` is `v0.49.0 + 7 commits`, commit `08915ee`) and Python packages:

```powershell
$Root = "<AI_ROOT>"
git clone https://github.com/comfyanonymous/ComfyUI.git "$Root\ComfyUI-app"
git -C "$Root\ComfyUI-app" checkout 08915eed4d82ef3503c78de6613f2e82faa5a8c0
git clone https://github.com/city96/ComfyUI-GGUF.git "$Root\ComfyUI-app\custom_nodes\ComfyUI-GGUF"
git -C "$Root\ComfyUI-app\custom_nodes\ComfyUI-GGUF" checkout 6ea2651e7df66d7585f6ffee804b20e92fb38b8a
git clone https://github.com/kijai/ComfyUI-MMAudio.git "$Root\ComfyUI-app\custom_nodes\ComfyUI-MMAudio"
git -C "$Root\ComfyUI-app\custom_nodes\ComfyUI-MMAudio" checkout 8eaeb72edc3aaf2059b57f2d96a1f6f689f19ae2

uv venv --python 3.12 "$Root\ComfyUI-app\.venv"
uv pip install --python "$Root\ComfyUI-app\.venv\Scripts\python.exe" --index-url https://download.pytorch.org/whl/cu130 torch==2.14.1 torchvision==0.29.1 torchaudio==2.11.0
uv pip install --python "$Root\ComfyUI-app\.venv\Scripts\python.exe" -r "$Root\ComfyUI-app\requirements.txt"
uv pip install --python "$Root\ComfyUI-app\.venv\Scripts\python.exe" -r "$Root\ComfyUI-app\custom_nodes\ComfyUI-GGUF\requirements.txt"
uv pip install --python "$Root\ComfyUI-app\.venv\Scripts\python.exe" -r "$Root\ComfyUI-app\custom_nodes\ComfyUI-MMAudio\requirements.txt"
uv pip install --python "$Root\ComfyUI-app\.venv\Scripts\python.exe" triton-windows==3.9.0.post30 sageattention==1.0.6
```

Copy `comfyui/custom_nodes/ollama_vram_guard/__init__.py` and the 5 workflow JSONs from `comfyui/workflows/`, and place the model weights under `ComfyUI-app\models\` (on a fresh repo clone, `ComfyUI-app` avoids colliding with the tracked `comfyui/` folder on case-insensitive Windows NTFS):

| Pipeline | Relative path under `ComfyUI-app\models\` (or `ComfyUI\models\`) | Size |
| :--- | :--- | ---: |
| `Z-Image-Turbo` (default, 12 GB+) | `diffusion_models\z_image_turbo_bf16.safetensors` | `11.46 GB` |
| `Z-Image-Turbo` (optional 8 GB GGUF) | `unet\z-image-turbo-Q4_K_M.gguf` | `4.20 GB` |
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
| `MMAudio 44k v2` | `mmaudio\mmaudio_large_44k_v2_fp16.safetensors` | `1.92 GB` |
| `MMAudio 44k v2` | `mmaudio\apple_DFN5B-CLIP-ViT-H-14-384_fp16.safetensors` | `1.84 GB` |
| `MMAudio 44k v2` | `mmaudio\mmaudio_vae_44k_fp16.safetensors` | `0.57 GB` |
| `MMAudio 44k v2` | `mmaudio\mmaudio_synchformer_fp16.safetensors` | `0.44 GB` |
| `MMAudio 44k v2` | `mmaudio\nvidia\bigvgan_v2_44khz_128band_512x\{bigvgan_generator.pt, config.json}` | `0.46 GB` |

## 5. Docker stack, secrets, and offline caches

Compose uses relative volume paths (`./data`, `./filters`, `${COMFYUI_WORKFLOWS_DIR:-../comfyui/workflows}`, `${WORKSPACE_DIR:-../workspace}`) from `docker/`. Optional overrides (`COMFYUI_WORKFLOWS_DIR`, `WORKSPACE_DIR`, `CORS_ALLOW_ORIGIN`) can be placed in `.env`.

Generate random local secrets (never commit `.env`, `Caddyfile`, `searxng/settings.yml`, or `caddy/data/`):

```powershell
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
function New-Hex([int]$n){ $b = New-Object byte[] $n; $rng.GetBytes($b); ([BitConverter]::ToString($b) -replace '-','').ToLower() }
@"
WEBUI_SECRET_KEY=$(New-Hex 16)
JUPYTER_TOKEN=$(New-Hex 24)
LLAMA_SERVER_API_KEY=$(New-Hex 24)
"@ | Set-Content docker\.env -Encoding ASCII
Write-Host "SearXNG secret_key: $(New-Hex 32)"
```

`WEBUI_SECRET_KEY`, `JUPYTER_TOKEN`, and `LLAMA_SERVER_API_KEY` are all required and fail fast if missing or left at `REPLACE_WITH_*` placeholders (in `docker-compose.yml`, `Start-AI-Stack.ps1`, `Start-LlamaServer.ps1`, `sync_webui_config.py`, and the Jupyter container entrypoint). `Start-AI-Stack.ps1` reads `.env` via `scripts/Common.psm1` and scopes secrets strictly per child process (`llama-server` and ComfyUI only receive `LLAMA_SERVER_API_KEY`, never `WEBUI_SECRET_KEY` or `JUPYTER_TOKEN`). Pass `-Rebuild` to `Start-AI-Stack.ps1` whenever you edit a Dockerfile so Docker rebuilds the local images.

On the very first boot (or when adding new modules later), run `scripts\Start-AI-Stack.ps1 -BootstrapOnline` (which temporarily passes `HF_HUB_OFFLINE=0` and `TRANSFORMERS_OFFLINE=0` without editing `docker-compose.yml`), then pull the CPU audio models if `voice` is enabled:

```powershell
docker exec open-webui-speaches speaches-cli model download Systran/faster-whisper-base
docker exec open-webui-speaches speaches-cli model download speaches-ai/Kokoro-82M-v1.0-ONNX
```

Put the 6 Piper ONNX voices (and their `.onnx.json` files) in `docker/tts-router/models/`: `de_DE-lila_hokuspokus-high`, `de_DE-ramona-low`, `de_DE-thorsten-high`, `en_US-amy-medium`, `tr_TR-antalia-medium`, `tr_TR-fettah-medium`.

Create the first admin account at `https://localhost:3000`, run `docker exec open-webui python3 /app/sync_webui_config.py` so `BAAI/bge-reranker-v2-m3` caches locally, then set `HF_HUB_OFFLINE=1` and `TRANSFORMERS_OFFLINE=1` back on. `Start-AI-Stack.ps1` waits for Open WebUI `/health` before running `sync_webui_config.py` on subsequent starts and prints any failure instead of silencing it.

## 6. Firewall and local root CA

Run `scripts/harden_firewall.ps1` once as Administrator, passing your LAN subnet CIDR:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\harden_firewall.ps1 -LanSubnet 192.168.1.0/24
```

It disables Windows' default `Query User` inbound Allow rules only for `ollama.exe` and executables inside this install folder (leaving Docker Desktop and `uv` Python rules untouched), replaces `AI-Stack:*` rules atomically (creating all new rules before deleting old ones, rolling back on failure), restricts `:11434`, `:8085`, and `:8188` to loopback and WSL2 subnets only, limits `:3000` to `-LanSubnet` on the Private profile, and blocks non-loopback IPv6 (`::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff`) on all four ports.

To avoid certificate warnings and unlock the microphone on mobile browsers, export Caddy's root CA and install it as a trusted root certificate on PC and phone:

```powershell
Copy-Item docker\caddy\data\caddy\pki\authorities\local\root.crt docker\caddy-root-ca.crt -Force
```

## 7. Quick sanity checks

```powershell
# All 9 containers up on 7 networks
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

# Unit tests and linter (no GPU or containers required)
pip install -e ".[dev]"
ruff check docker comfyui tests scripts
pytest -v
pwsh -NoProfile -File tests/test_scripts.ps1
```

> **Note on ComfyUI Python dependencies:** `ComfyUI`, `ComfyUI-GGUF`, and `ComfyUI-MMAudio` are pinned to exact git commits, but their `requirements.txt` files are resolved at install time against GPU-specific PyTorch/CUDA wheel indices rather than a repo-committed hash lock file.

## 8. Modular profiles and helper scripts

`docker-compose.yml` uses Docker Compose profiles (`rag`, `search`, `voice`, `sandbox`, `lan-https`). When `AI_STACK_MODULES` is unset, `Start-AI-Stack.ps1` and `sync_webui_config.py` default to the full 8-module workstation. For selective or hardware-adapted installs (including 8 GB VRAM GPUs and 16 GB RAM hosts):

- `scripts\Probe-Hardware.ps1 -Json` inspects GPU VRAM, Compute Capability, CUDA driver, RAM, disk space, and LAN subnet and computes a tier recommendation (`T0`–`T5`).
- `scripts\Get-CuratedModels.ps1 -Tier <T0..T5> -Json` filters the curated catalog (`model-catalog.json`) by VRAM, RAM, use case (general, coding, reasoning, vision, fast, embeddings), and tool-calling requirements.
- `scripts\Install-Prereqs.ps1` checks VT-x/Hypervisor, installs missing `Git`, `uv`, `Ollama`, and `Docker Desktop` via `winget`, and records installed Ollama/Docker versions (**does not** touch `OLLAMA_HOST`; `Set-OllamaHostConfig` configures Ollama after firewall rules are in place).
- `scripts\Init-StackConfig.ps1` generates random secrets, `.env` (`AI_STACK_MODULES`, `COMPOSE_PROFILES`, `COMFYUI_PIPELINES`, thread counts), `Caddyfile`, `searxng/settings.yml`, `presets.ini`, `stack.config.json`, and safely merges `.wslconfig`.
- `scripts\Install-ModuleAssets.ps1` downloads Ollama models, Piper voices, `llama-server` + `Qwen4-35B-A3B`, and ComfyUI (`ComfyUI-app` on repo clones) + weights for enabled modules only (supports `-DryRun -Json` disk preflight).
- `scripts\Test-AI-Stack.ps1` verifies enabled containers, host UI reachability, host bridges, Jupyter air-gap, and firewall rules (pass `-Diagnose` for troubleshooting).
- `scripts\Uninstall-AI-Stack.ps1` cleanly stops the stack and removes Desktop shortcuts (optional `-RemoveFirewallRules` and `-PurgeModels`).
- Pass `-LocalhostOnly` to `scripts\harden_firewall.ps1` when `lan-https` is disabled (uses `docker-compose.localhost.yml` on `127.0.0.1:3000` while still blocking `:11434`, `:8085`, `:8188`, and `:3000` from the LAN).

## 9. Backup and restore

`Backup-StackState` saves `.env`, `stack.config.json`, `presets.ini`, `Caddyfile`, `settings.yml`, and an online SQLite backup of `docker/data/webui.db` to `<AI_ROOT>\backups\<yyyyMMdd-HHmmss>\` before upgrades and before `-Phase apply` on existing installs (keeps the newest 5 backups, restricted to the current user via `icacls`).

To restore a backup:

1. Stop the stack: `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Stop-AI-Stack.ps1`
2. Copy the backed-up files back to their original locations (`docker\.env`, `stack.config.json`, `llama-server\presets.ini`, `docker\Caddyfile`, `docker\searxng\settings.yml`, and `docker\data\webui.db`).
3. Start the stack: `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Start-AI-Stack.ps1 -NoBrowser`

## 10. Multi-GPU note and sharing models

- Only the first NVIDIA GPU reported by `nvidia-smi` is considered when probing VRAM, CUDA version, and tier recommendations.
- In Open WebUI v0.14.0, non-admin users only see models that have a saved row and a read grant. `Init-StackConfig.ps1` writes the fit-filtered model list to `CHAT_MODELS` in `.env`, and `sync_webui_config.py` creates saved rows with a public read grant on first creation only. To hide a model from non-admins, remove its public grant in *Admin Panel -> Settings -> Models* (subsequent syncs preserve your removal). To share another model, add a read grant there.
