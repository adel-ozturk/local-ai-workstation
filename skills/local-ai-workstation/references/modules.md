# Module Matrix and Lifecycle

Every module except `core` is optional. Users can start small and add or remove modules later without losing Open WebUI accounts, chats, or knowledge bases.

## Modules

| Module | Compose profile | Host process | Added Docker RAM cap | Est. disk | Depends on | Summary |
| :--- | :--- | :--- | ---: | ---: | :--- | :--- |
| `core` | *(always on)* | Ollama (`:11434`) | `2.75 GiB` | `12–20 GB` | Host | Open WebUI + Ollama chat model sized to VRAM tier |
| `rag` | `rag` | none | `+2.00 GiB` | `+4 GB` | `core` | Docling PDF/DOCX extraction + embeddings + hybrid reranker |
| `search` | `search` | none | `+0.38 GiB` | `+0.5 GB` | `core` | Local SearXNG JSON metasearch |
| `voice` | `voice` | none | `+2.38 GiB` | `+2–7 GB` | `core` | CPU-only Faster-Whisper STT + Piper/Kokoro TTS (`0 MiB` audio VRAM) |
| `heavy-llm` | *(host only)* | `llama-server` (`:8085`) | `+0 GiB` | `+31 GB` | `core` | Router mode (5-min idle sleep to `0 MiB` VRAM) + `vram_arbitrator` |
| `media` | *(host only)* | ComfyUI (`:8188`) | `+0 GiB` | `+15–78 GB` | `core` | Native ComfyUI + `ollama_vram_guard` + selectable image/video pipelines |
| `sandbox` | `sandbox` | none | `+1.38 GiB` | `+2.5 GB` | `core` | Air-gapped Jupyter (`internal: true`) + split admin-only `mcp-web` (3 tools) and `mcp-workspace` (4 tools, `internal: true`) |
| `lan-https` | `lan-https` | none | `+0.19 GiB` | `+0.1 GB` | `core` | Caddy `:3000` TLS 1.3/HTTP3 + LAN firewall + local Root CA |

## Quick-Pick Bundles

- **Starter (`core`, `search`):** Local chat + private web search (~15 GB disk). Works on 16 GB RAM and 6–8 GB VRAM (or CPU-only with small models).
- **Daily Assistant (`core`, `rag`, `search`, `voice`):** Adds PDF/DOCX RAG and CPU voice calls (~22–28 GB disk).
- **Full Workstation:** All modules supported by the user's detected GPU VRAM and system RAM. Incompatible heavy pipelines (`wan-video`, `qwen-edit`, `heavy-llm` on 8 GB VRAM or 16 GB RAM) are automatically unchecked.

## Localhost vs. `lan-https`

- When `lan-https` is **off**: `Start-AI-Stack.ps1` automatically layers `docker/docker-compose.localhost.yml`, binding `open-webui` to `127.0.0.1:<port>` over plain HTTP with `WEBUI_SESSION_COOKIE_SECURE=False`. Desktop microphone access still works because `http://localhost` is a Secure Context, and `harden_firewall.ps1 -LocalhostOnly` still blocks `:11434`, `:8085`, `:8188`, and `:<port>` from the LAN.
- When `lan-https` is **on**: Caddy serves HTTPS/HTTP3 on `:<port>` (`tls internal`), `harden_firewall.ps1 -LanSubnet <CIDR>` restricts `:<port>` to the Private LAN subnet, and `caddy-root-ca.crt` is trusted on Windows and mobile devices.

## Day-2 Upgrades and Removals

- **Adding a module:** Run `Init-StackConfig.ps1` with the expanded `-Modules` list (preserving existing secrets), run `Install-ModuleAssets.ps1` to fetch only missing weights/models, run `Start-AI-Stack.ps1 -BootstrapOnline -Rebuild` (pulling Speaches/reranker caches if newly added), then lock back to offline with `Start-AI-Stack.ps1 -NoBrowser` and verify with `Test-AI-Stack.ps1`.
- **Removing a module:** Run `Init-StackConfig.ps1` with the reduced `-Modules` list, then run `Start-AI-Stack.ps1 -NoBrowser`. `Start-AI-Stack.ps1` stops and removes containers for deactivated profiles, and `sync_webui_config.py` turns off the disabled endpoints in Open WebUI's SQLite config. Ask before deleting model weights on disk.
