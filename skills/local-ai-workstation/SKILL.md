---
name: local-ai-workstation
description: >-
  Installs, customizes, upgrades, and diagnoses the modular Windows 11 local AI
  workstation stack (Ollama, Open WebUI, Docling RAG, SearXNG, CPU voice,
  llama-server, ComfyUI, air-gapped Jupyter, MCP tools, and Caddy LAN HTTPS).
  Use when the user asks to set up, install, adapt to their GPU/RAM, add or
  remove modules, re-tune after a hardware upgrade, or troubleshoot this stack
  on Windows.
---

# Local AI Workstation Builder Skill (Windows 11)

This skill orchestrates a modular, hardware-adaptive installation of
`adel-ozturk/local-ai-workstation` on Windows 11 using the repository's tested
scripts and configs. Never hand-write `vram_arbitrator.py`,
`ollama_vram_guard`, `mcp-tools/server.py`, `harden_firewall.ps1`, or ad-hoc
Docker Compose files from scratch — prefer the single-command orchestrator
`scripts/Setup-AI-Workstation.ps1` (`-Phase plan` -> `-Phase apply ... -Approved` -> `-Phase verify`)
which enforces probing, user approval, resumable state, and strict verification.

## Reference Files (Load On Demand)

- Module matrix, presets, and Day-2 lifecycle: [modules.md](./references/modules.md)
- GPU VRAM, Compute Capability, RAM, and CPU sizing: [hardware-tiers.md](./references/hardware-tiers.md)
- Curated model picks by hardware tier and use case: [model-guide.md](./references/model-guide.md)
- Verified Ollama tags, Piper voice URLs, and ComfyUI pipelines: [model-catalog.json](./references/model-catalog.json)
- Symptom-to-fix diagnostic guide: [troubleshooting-playbook.md](./references/troubleshooting-playbook.md)

## Hard Safety Rules

1. Never print, quote, or echo secrets from `.env`, `searxng/settings.yml`, `webui.db`, or Caddy private keys.
2. Never install packages, edit `.wslconfig`, download weights, or trigger UAC before the user confirms the Phase 2 plan card.
3. Never overwrite an existing `OLLAMA_MODELS` directory or non-empty `%USERPROFILE%\.ollama\models` containing user models unless the user explicitly asks to move it.
4. Always back up and merge `C:\Users\<USER>\.wslconfig` via `scripts/Init-StackConfig.ps1` instead of replacing it.
5. Run `scripts\harden_firewall.ps1` BEFORE configuring Ollama or downloading assets (one UAC prompt for firewall); with `lan-https`, LAN access stays off until the first admin account exists, and `-Phase verify` exports `caddy-root-ca.crt` and pauses at `awaiting_ca_trust` until the user manually trusts the CA in `Cert:\CurrentUser\Root`.
6. Save progress in `<AI_ROOT>\install-state.json` before any reboot or manual GUI step so a new chat can resume cleanly.

## Mode Routing

Check the user's intent and `<AI_ROOT>\stack.config.json` / `<AI_ROOT>\install-state.json`:

- **Fresh install or resume:** Follow Phases 0–8 below.
- **Add or remove modules:** Re-probe hardware if needed, update `stack.config.json` via `Init-StackConfig.ps1`, install only delta assets via `Install-ModuleAssets.ps1`, run `Start-AI-Stack.ps1 -BootstrapOnline -Rebuild` (or `Start-AI-Stack.ps1` when removing), run `Test-AI-Stack.ps1`. Ask explicitly before deleting any large model weight folders.
- **Hardware upgrade / re-tune:** Run `Probe-Hardware.ps1 -Json`, compare old vs. new tier in `stack.config.json`, propose updated `OLLAMA_CONTEXT_LENGTH`, chat models, `COMFYUI_PIPELINES`, `COMFYUI_FLAGS`, and `.wslconfig`, then apply on approval.
- **Troubleshoot / doctor:** Run `scripts\Test-AI-Stack.ps1 -Diagnose` and consult [troubleshooting-playbook.md](./references/troubleshooting-playbook.md).

## Execution Phases

### Phase 0: OS Check and Locate or Fetch Repository

1. **OS check:** Confirm the host is **Windows 11**. If the user is on macOS or Linux, stop immediately and explain that this stack and its PowerShell scripts target Windows 11.
2. **Locate or fetch repo** (never install inside a OneDrive-synced folder such as `OneDrive\Desktop` or `OneDrive\Documents` — OneDrive locks `webui.db` and tries to sync 50–120 GB of weights; always use a local path like `C:\AI` or `E:\LocalAI`):
   - **Already in repo:** If the current directory already contains `docker/docker-compose.yml` and `scripts/Common.psm1`, use it as `<AI_ROOT>`.
   - **Invoked from a GitHub URL or standalone skill (`npx skills add ...`) with local terminal access:** Check free drive space directly with `[System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } | Select-Object Name, @{n='FreeGB';e={[math]::Round($_.AvailableFreeSpace/1GB,1)}}` (no repo scripts needed yet), pick a local folder on the largest drive (e.g., `C:\AI` or `E:\LocalAI`), and clone `https://github.com/adel-ozturk/local-ai-workstation.git` (`main`) into `<AI_ROOT>`. If `git` is not installed yet, download and extract `https://github.com/adel-ozturk/local-ai-workstation/archive/refs/heads/main.zip` into `<AI_ROOT>` so Phase 1 probing works before installing anything (no UAC needed yet).
   - **Web-chat AI (no local terminal access — ChatGPT, Claude.ai, Gemini web):** Ask the user to run this single read-only bootstrap + probe snippet in Windows PowerShell and paste the output back into chat (they can change `C:\AI` to another non-OneDrive drive if desired):
     ```powershell
     $Root = "C:\AI"
     if (-not (Test-Path "$Root\scripts\Common.psm1")) {
         if (Get-Command git -ErrorAction SilentlyContinue) {
             git clone https://github.com/adel-ozturk/local-ai-workstation.git $Root
         } else {
             New-Item -ItemType Directory -Path $Root -Force | Out-Null
             $zip = "$env:TEMP\local-ai-workstation.zip"; $tmp = "$env:TEMP\local-ai-workstation-extract"
             Invoke-WebRequest -Uri "https://github.com/adel-ozturk/local-ai-workstation/archive/refs/heads/main.zip" -OutFile $zip
             Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
             Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
             Get-ChildItem -LiteralPath "$tmp\local-ai-workstation-main" -Force | Copy-Item -Destination $Root -Recurse -Force
             Remove-Item -LiteralPath $zip, $tmp -Recurse -Force -ErrorAction SilentlyContinue
         }
     }
     Set-Location $Root
     powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan -Json
     ```
     Use the pasted JSON (`probe` + `curated_models` + `warnings`) to present the Phase 2 selection card, then output the exact copy-paste `Setup-AI-Workstation.ps1 -Phase apply ... -Approved` and `-Phase verify` commands tailored to their choices.
3. **Resume check:** If `<AI_ROOT>\install-state.json` exists, report completed phases and resume from the next incomplete stage.

### Phase 1: Silent Hardware and Environment Probe

Run read-only discovery via the single-command planner (which runs `Probe-Hardware.ps1 -OutFile probe.json` + `Get-CuratedModels.ps1` together and returns `probe`, `curated_models`, `warnings`, `suggested_port`, and `next_command`):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan -RootDir "<AI_ROOT>" -Json
```

*(You can also run `scripts\Probe-Hardware.ps1 -Json -OutFile "<AI_ROOT>\probe.json"` and `scripts\Get-CuratedModels.ps1 -ProbeJson "<AI_ROOT>\probe.json" -Json` individually.)*

Read `probe.json` for GPU name, VRAM, Compute Capability, CUDA version, iGPU presence, `non_nvidia_gpu_detected`, `high_vram_in_use`, `cpu.wmi_available`, RAM, CPU cores, free disk on `C:` and `<AI_ROOT>`, `tools.wsl.wsl_enabled`, installed tools, occupied ports, existing Ollama models, and default-route LAN IP/CIDR/NetworkCategory.
- **Sandboxed agent shell:** If `cpu.wmi_available` is `false` (or `.wslconfig`/WSL/`winget`/network calls are restricted), run Phases 1–8 outside the sandbox (with user approval) or give the user the exact commands to run in Windows PowerShell.
- If `gpu.high_vram_in_use` is `true` (`> 2000 MiB` currently occupied), ask the user to close games or heavy GPU apps before benchmarking/running models.
- If `gpu.non_nvidia_gpu_detected` is `true` (AMD Radeon or Intel Arc with no NVIDIA CUDA GPU), explain clearly that ComfyUI CUDA and `llama-server` CUDA require NVIDIA, and offer the `T0` CPU-only stack (`core`, `search`, optional `rag`).

### Phase 2: One Consolidated Selection and Approval Gate

Run `scripts\Get-CuratedModels.ps1 -ProbeJson "<AI_ROOT>\probe.json" -Json` to get the exact hardware-compatible shortlist from [model-catalog.json](./references/model-catalog.json) (see [model-guide.md](./references/model-guide.md)).

Present one concise summary card containing:
- Detected hardware and computed tier (`T0`–`T5`; see [hardware-tiers.md](./references/hardware-tiers.md)).
- Recommended install folder and free disk space on both `C:` and `<AI_ROOT>`.
- Quick-pick bundles (`Starter`, `Daily Assistant`, `Full Workstation`) or custom module selection from [modules.md](./references/modules.md), with hardware-incompatible items clearly unchecked and explained.
- Model choice: offer 1-click **Recommended defaults** for their GPU, OR curated picks by use case (**General/Vision**, **Coding**, **Reasoning**, **Fast**, **Embeddings**), OR **Bring Your Own** any Ollama tag (if `search`, `sandbox`, or `media` is enabled, ensure at least one primary model supports `tools`).
- Only the follow-ups that apply: voice languages if `voice` is chosen (`de`, `en`, `tr` support automatic per-utterance detection via `auto`; `es`, `fr`, `it`, `pl`, `nl`, `pt` are auto-registered in `voices.json` and selected by voice name in Open WebUI), ComfyUI pipelines if `media` is chosen, LAN phone access (`lan-https`) yes/no, and optional Desktop shortcuts yes/no.
- Total estimated download size (GB) on `<AI_ROOT>` plus Docker `C:` overhead, and the exact list of manual prompts (1 UAC prompt for Windows Firewall, plus installer UAC prompts if Git or Docker Desktop are not yet installed, 1 Windows certificate confirmation if `lan-https` is enabled, Docker Desktop license if fresh install, and creating the Open WebUI admin account).

Wait for explicit user approval before proceeding to Phase 3.

### Phases 3–7 Fast Path (Recommended Orchestrator)

After the user approves the Phase 2 plan card, run Phases 3–7 in one resumable command (note: `-Approved` is a workflow convention, not a security control; `-Phase apply` runs in 7 steps: Probe -> Prereqs -> Config -> Firewall -> Bind Address & Ollama -> Verified Asset Downloads -> First-Boot Bootstrap, keeping LAN/Caddy off until an admin exists):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 `
  -Phase apply -RootDir "<AI_ROOT>" -Modules <comma-list> -ChatModels <comma-list> -Approved
```

Once the user creates their Open WebUI Admin account at `http://localhost:<port>`, run `-Phase verify`. If `lan-https` is enabled and Caddy's Root CA is not yet trusted, `-Phase verify` starts Caddy, exports `caddy-root-ca.crt`, checkpoints `awaiting_ca_trust`, and prints the manual `Import-Certificate` command; re-run `-Phase verify` after trusting the CA to complete strict verification:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase verify -RootDir "<AI_ROOT>"
```

Or run the individual phase scripts below if you need fine-grained control or Day-2 edits:

### Phase 3: Prerequisites (Reboot-Safe)

Run `scripts\Install-Prereqs.ps1 -RootDir "<AI_ROOT>" -ProbeJson "<AI_ROOT>\probe.json"`. It checks VT-x/Hypervisor, checks `wsl --status`, installs missing `Git`, `uv`, `Ollama`, `Docker Desktop` via `winget`, records installed Ollama/Docker versions in `install-state.json`, and checkpoints if Docker Desktop needs a reboot or license acceptance. **It does not modify `OLLAMA_HOST` or restart Ollama.**

### Phase 4: Configuration, Firewall, and Backend Bind Address

1. Run `Init-StackConfig.ps1` with `-ProbeJson "<AI_ROOT>\probe.json"` plus the user's chosen modules, models, languages, and optional `-LanMode` / `-CreateShortcuts` (all hardware/CUDA/SageAttention/thread/LAN facts and `Get-MemoryBudget` checks flow automatically).
2. Run `scripts\harden_firewall.ps1` as Administrator BEFORE configuring Ollama or starting Docker.
3. Choose `backend_bind` (`127.0.0.1` if Docker reaches loopback, else `0.0.0.0` only when `AI-Stack:*` block rules exist) via `Get-BackendBindAddress`, then configure and restart Ollama via `Set-OllamaHostConfig` in `Common.psm1`.

### Phase 5: Disk Preflight and Verified Asset Downloads

Run a JSON disk preflight first (`-DryRun -Json`), then execute downloads (`Install-ModuleAssets.ps1` verifies byte size and SHA-256 on `.part` files against `model-catalog.json` schema v3 before renaming, records verified files in `state\asset-manifest.json`, and stops on mismatched legacy files unless `-ReplaceMismatched` is passed):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-ModuleAssets.ps1 -RootDir "<AI_ROOT>" -DryRun -Json
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-ModuleAssets.ps1 -RootDir "<AI_ROOT>"
```

### Phase 6: First-Boot Cache Bootstrap and Admin Creation

1. Start the stack online (`-BootstrapOnline` attaches `docker-compose.bootstrap.yml` temporarily so `speaches` and `docling` can cache models; with `lan-https`, Caddy stays off and Open WebUI binds to `127.0.0.1` until an admin exists):
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Start-AI-Stack.ps1 -BootstrapOnline -NoBrowser
   ```
2. Open `http://localhost:<port>` and pause for the user to create their first Admin account.

### Phase 7: Sync, Offline Lock, and Optional LAN CA Trust

Run `scripts\Setup-AI-Workstation.ps1 -Phase verify -RootDir "<AI_ROOT>"` (syncs SQLite config while preserving user edits, restarts without `docker-compose.bootstrap.yml` and with `HF_HUB_OFFLINE=1`, starts Caddy and exports `caddy-root-ca.crt` if `lan-https` is enabled, checkpoints `awaiting_ca_trust` until the user manually trusts the CA, then runs strict verification).

### Phase 8: Verification and Handoff

Run strict verification:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Test-AI-Stack.ps1 -RootDir "<AI_ROOT>" -Strict
```

Report the verified URL(s), enabled modules, GPU/VRAM state, and (if `lan-https` is enabled) the 3-step phone CA install instructions and router DHCP reservation reminder. Also share two quick Windows/gaming tips:
- In Docker Desktop Settings -> General, disable **Start Docker Desktop when you sign in** so WSL2 RAM stays free until you run `Start-AI-Stack.ps1`.
- In NVIDIA Control Panel -> Manage 3D Settings, set **CUDA – Sysmem Fallback Policy** to **Prefer No Sysmem Fallback** so LLMs/ComfyUI do not silently spill into slow system RAM.

For clean teardown later, use `scripts\Uninstall-AI-Stack.ps1` (pass `-PurgeModels` only to delete weights/caches while keeping Open WebUI accounts/chats; pass `-PurgeUserData` only if the user explicitly confirms deleting `webui.db`, chats, secrets, and configs).
