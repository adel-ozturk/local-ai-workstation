# Troubleshooting Playbook

Run `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Test-AI-Stack.ps1 -Diagnose` first, then match the symptom below.

## Installation and Prerequisites

- **Docker Desktop fails with `0x80370102`:** BIOS virtualization (Intel VT-x / AMD SVM) is disabled. Enable it in BIOS/UEFI, reboot, and resume from `install-state.json`.
- **Docker Desktop hangs on first launch:** The Terms of Service GUI is waiting for acceptance. Ask the user to click Accept in Docker Desktop, then re-run `docker info`.
- **`winget` installed a tool but the command is still not found:** Refresh `$env:Path` from Machine and User registry scopes before retrying.
- **PyTorch `cu130` fails `torch.cuda.is_available()`:** Driver supports an older CUDA version (`12.4–12.9`). Reinstall PyTorch in `ComfyUI-app\.venv` (or `ComfyUI\.venv`) using `--index-url https://download.pytorch.org/whl/cu126` or `cu128`, or update the NVIDIA driver.
- **ComfyUI crashes on startup with Triton/SageAttention error (RTX 20xx/16xx/50xx):** Remove `--use-sage-attention` from `COMFYUI_FLAGS` in `.env` so ComfyUI uses PyTorch SDPA.

## Networking, Firewall, and Mobile Access

- **Phone cannot reach `https://<LAN_IP>:3000`:**
  1. Check `Get-NetConnectionProfile`: if `NetworkCategory` is `Public`, switch it to `Private`.
  2. Confirm the PC's LAN IP matches `Caddyfile` and `CORS_ALLOW_ORIGIN` in `.env`; set a static DHCP lease on the router.
  3. Re-run `scripts\harden_firewall.ps1 -LanSubnet <CIDR>` as Administrator.
  4. If a third-party firewall (Norton, Bitdefender, Kaspersky, GlassWire) is active, add equivalent inbound rules there.
- **Mobile browser blocks microphone access:** Plain HTTP and untrusted self-signed HTTPS block `getUserMedia()`. Enable `lan-https`, export `docker\caddy-root-ca.crt`, install it as a trusted root CA on the phone (and enable it under iOS Certificate Trust Settings).
- **Port 3000 already in use:** Set `WEBUI_PORT=3001` (or another free port) via `Init-StackConfig.ps1 -RootDir "<AI_ROOT>" -WebUiPort 3001` and re-run `harden_firewall.ps1 -WebUiPort 3001`.

## GPU, VRAM, and Runtime Issues

- **Ollama drops below 20 tok/s:** Run `ollama ps` and `nvidia-smi`. A game, browser, or Wallpaper Engine is holding VRAM and forcing layers onto CPU. Pause background GPU apps or lower `OLLAMA_CONTEXT_LENGTH`.
- **Qwen-Image-Edit produces black 3 KB PNGs:** Ensure the workflow uses `ModelUsePyTorchAttention` from `ollama_vram_guard` (included in `openwebui_qwen_image_edit_api.json`).
- **Wan 2.2 14B MoE OOMs between High-Noise and Low-Noise stages:** Requires 12 GB+ VRAM and 32 GB+ RAM, plus `FreeLatentVRAM` between samplers in `openwebui_wan22_14b_video_api.json`.
- **Deactivated module container still running after removing a module:** Re-run `scripts\Start-AI-Stack.ps1 -NoBrowser` (it explicitly removes containers belonging to inactive profiles) and verify with `docker ps`.
- **`Stop-AI-Stack.ps1` skipped `wsl --shutdown`:** Another non-Docker WSL2 distro (such as Ubuntu) is running. Pass `-ForceWslShutdown` only if you want to terminate all WSL2 distros.
