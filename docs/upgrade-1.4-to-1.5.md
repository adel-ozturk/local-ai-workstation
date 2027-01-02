# Upgrading from v1.4.1 to v1.5.0

Upgrading preserves your Open WebUI accounts, chats, knowledge bases, downloaded models, and any custom OpenAI / image / video / MCP providers you added in the UI.

## Security notice

Up to 1.4.1, every approved user could read and change files in `/workspace` via `POST /api/v1/utils/code/execute` because `code_execution.engine` pointed at the shared Jupyter container. In v1.5.0, `code_execution.engine` is set and security-locked to `pyodide` (runs in the user's browser) while the code interpreter stays on Jupyter (admin-only unless granted). Existing databases are corrected automatically on the first sync.

## What changes in v1.5.0

1. **Network isolation:** `services_net` and `mcp_net` are replaced by 7 dedicated networks (`edge_net`, `rag_net`, `voice_net`, `search_net`, `mcp_web_net`, `mcp_workspace_net`, `jupyter_sandbox`) plus a bootstrap-only `bootstrap_net`.
2. **Split MCP servers:** `open-webui-mcp-tools` is replaced by `open-webui-mcp-web` (3 web/utility tools, no `/workspace`) and `open-webui-mcp-workspace` (4 workspace tools, `internal: true` no internet). `sync_webui_config.py` automatically migrates `local-mcp-tools` while keeping your custom MCP servers.
3. **3-way config sync:** `sync_webui_config.py` tracks managed defaults in `docker/data/.ai-stack-sync.json` (secrets hashed) so your UI edits and extra providers survive restarts.
4. **Language detection:** `tts-router` switches to `lingua-language-detector==2.2.0` (requires rebuilding the `tts-router` image).
5. **Verified downloads:** `model-catalog.json` moves to `schema_version: 3` with pinned commit SHAs and SHA-256 hashes. Existing weight files that do not match the catalog hash stop with a clear message unless you pass `-ReplaceMismatched`.
6. **Backend bind address:** `Start-AI-Stack.ps1` reads `backend_bind` from `stack.config.json` (defaulting safely to `127.0.0.1` unless `0.0.0.0` is stored and `AI-Stack:*` firewall rules exist).

## Upgrade steps

Use the automated upgrade phase (backs up state with SQLite online backup, re-probes hardware, preserves user config edits, updates pinned components, rebuilds local images, and runs strict verification):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase upgrade -RootDir "<AI_ROOT>" -Approved
```

Or run the manual steps:

1. Stop the running v1.4.1 stack:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Stop-AI-Stack.ps1
   ```
2. Pull v1.5.0 (`git pull`).
3. Re-run `Init-StackConfig.ps1` (preserves your existing `.env` secrets, modules, and models):
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Init-StackConfig.ps1 -RootDir "<AI_ROOT>"
   ```
4. If you have not run `harden_firewall.ps1` recently, run it once as Administrator so `AI-Stack:*` block rules for ports `11434`, `8188`, and `8085` are present.
5. Start the stack with `-Rebuild` so Docker rebuilds `mcp-tools` (split into `mcp-web`/`mcp-workspace`), `tts-router` (with `lingua`), and `jupyter` (updated lock file), and removes the legacy `open-webui-mcp-tools` container:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Start-AI-Stack.ps1 -Rebuild -NoBrowser
   ```
6. Run strict verification:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Test-AI-Stack.ps1 -Strict
   ```
7. Optional: if you later want to reset all stack-managed Open WebUI settings back to defaults, run:
   ```powershell
   docker exec open-webui python3 /app/sync_webui_config.py --reset-managed
   ```
