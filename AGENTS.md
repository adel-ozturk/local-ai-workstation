# Agent Instructions (`local-ai-workstation`)

If the user asks you to install, customize, adapt to their hardware, add/remove modules, re-tune, or troubleshoot this local AI workstation on **Windows 11**, follow [skills/local-ai-workstation/SKILL.md](skills/local-ai-workstation/SKILL.md) and use the single-command orchestrator `scripts/Setup-AI-Workstation.ps1`.

Key rules:
1. Do not hardcode the 12 GB RTX 4070 SUPER reference steps from `docs/setup.md` onto other hardware. Always start read-only with `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan -Json`.
2. Present the Phase 2 plan card (hardware tier, chosen modules/models, disk impact on `C:` and `<AI_ROOT>`, and manual prompts) and wait for explicit user approval before running `-Phase apply ... -Approved`.
3. Never install inside a OneDrive-synced folder (`OneDrive\Desktop`, `OneDrive\Documents`), and never print or echo secrets from `docker/.env`, `docker/searxng/settings.yml`, `webui.db`, or Caddy private keys.
4. After the user creates their Open WebUI Admin account, run `scripts\Setup-AI-Workstation.ps1 -Phase verify` to sync SQLite, lock offline mode (`HF_HUB_OFFLINE=1`), and run strict verification.
5. On macOS or Linux, stop immediately and explain that this stack and its PowerShell scripts target Windows 11.
