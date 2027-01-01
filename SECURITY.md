# Security Policy and Threat Model

## Threat Model

`local-ai-workstation` is designed for a single trusted Windows 11 desktop on a private home LAN.

### Network exposure and container isolation

Docker Compose defines 7 dedicated networks (plus a temporary `bootstrap_net` used only during `-BootstrapOnline`):

| Service | Network | Internal | Can reach internet / `host.docker.internal`? |
| :--- | :--- | :--- | :--- |
| `docling` | `rag_net` | yes | No (blocked by `internal: true`) |
| `speaches`, `tts-router` | `voice_net` | yes | No (blocked by `internal: true`) |
| `mcp-workspace` | `mcp_workspace_net` | yes | No (blocked by `internal: true`) |
| `jupyter` | `jupyter_sandbox` | yes | No (blocked by `internal: true`) |
| `searxng` | `search_net` | no | Yes (needs outbound internet for web search) |
| `mcp-web` | `mcp_web_net` | no | Yes (needs outbound internet for `fetch_webpage_text`) |
| `caddy` | `edge_net` | no | Yes (terminates LAN HTTPS on port 3000) |
| `open-webui` | all 7 | n/a | Yes (control plane talking to Ollama, llama-server, ComfyUI) |

**Plainly stated:** On Docker Desktop for Windows, any container attached to a non-internal network can reach Windows host services via `host.docker.internal`. That means `open-webui`, `searxng`, `mcp-web`, and `caddy` can still reach host backends (`:11434`, `:8085`, `:8188`) if compromised. `docling`, `speaches`, `tts-router`, `mcp-workspace`, and `jupyter` are on `internal: true` networks with no route to the internet or the host.

Every container drops all Linux capabilities (`cap_drop: [ALL]`; `searxng` adds back only `CHOWN`, `SETGID`, `SETUID` for its upstream entrypoint) and sets `no-new-privileges:true`.

### Host backend bind address and firewall

- During setup, `Setup-AI-Workstation.ps1` applies Windows Firewall rules (`scripts/harden_firewall.ps1`) **before** configuring Ollama or starting backends.
- `Get-BackendBindAddress` probes whether Docker Desktop can reach a loopback-only Windows listener (`127.0.0.1`). If so, Ollama, ComfyUI, and `llama-server` bind to `127.0.0.1`. Otherwise they bind to `0.0.0.0` only when `AI-Stack:*` block rules for ports `11434`, `8188`, and `8085` exist (unless `-AcceptUnprotectedBackends` is explicitly passed).
- With `lan-https` enabled, `Start-AI-Stack.ps1` keeps Caddy off and binds Open WebUI to `127.0.0.1` until at least one admin account exists in `docker/data/webui.db`.

## Prompt injection

Splitting MCP tools into `mcp-web` (internet, no `/workspace` mount) and `mcp-workspace` (`/workspace` mount, `internal: true` no internet), capping URL length (`2,048` chars) and query length (`512` chars), blocking credentials and NAT64/6to4/Teredo private IPs, defaulting `write_workspace_file` to `overwrite=False`, and enabling Open WebUI tool approvals (`ENABLE_TOOL_PERMISSIONS=True`, `ENABLE_TOOL_PERMISSIONS_AUTO=True`) **reduce** the risk of prompt injection and data exfiltration, but **do not remove it**:

- The model can still read text from a web page via `mcp-web` and pass instructions or data into `mcp-workspace` (or vice versa) across turns.
- Automatic tool approval (`ENABLE_TOOL_PERMISSIONS_AUTO=True`) is judged by an LLM and can be fooled by adversarial text.
- **Recommendation:** Switch Open WebUI tool permissions to manual **"Ask"** mode whenever you combine web tools (`search_web`, `fetch_webpage_text`) with `/workspace` file tools in the same chat.

## Caddy Root CA private key risk

When `lan-https` is enabled, Caddy generates a local Root CA under `docker/caddy/data/caddy/pki/authorities/local/`. **Anyone who copies that private key can sign valid TLS certificates and impersonate any HTTPS website to every device that trusts `caddy-root-ca.crt`.**

- Restrict `docker/caddy/data` to your Windows user and `SYSTEM` (done automatically by `Start-AI-Stack.ps1`):
  ```powershell
  icacls docker\caddy\data /inheritance:r /grant:r "${env:USERNAME}:(OI)(CI)F" "SYSTEM:(OI)(CI)F"
  ```
- Never back up `docker/caddy/data` to shared cloud storage or commit it to git.
- **How to remove the Caddy Root CA from your devices:**
  - **Windows:** Open PowerShell and run:
    ```powershell
    Get-ChildItem Cert:\CurrentUser\Root | Where-Object { $_.Subject -like '*Caddy Local Authority*' } | Remove-Item
    ```
    (Run the same against `Cert:\LocalMachine\Root` in an Administrator shell if installed machine-wide.)
  - **iOS / iPadOS:** Settings -> General -> VPN & Device Management -> select the Caddy Local Authority profile -> Remove Profile (and disable in Settings -> General -> About -> Certificate Trust Settings).
  - **Android:** Settings -> Security & privacy -> More security & privacy -> Encryption & credentials -> Trusted credentials -> User -> tap Caddy Local Authority -> Remove.

## What is not protected

- **`-Approved` in `Setup-AI-Workstation.ps1`:** This switch is a workflow convention to prevent accidental execution; an AI agent with shell access can pass `-Approved` itself. It is **not** a security boundary.
- **Concurrent GPU arbitration:** `vram_arbitrator` and `ollama_vram_guard` are best-effort coordination, not a cross-process kernel mutex.
- **Shared voice language memory:** `tts-router` keeps a shared 60-second short-term language memory for utterances under 4 letters or near-ties; two simultaneous voice users can affect each other on ambiguous one-word chunks.
- **ComfyUI Python dependencies:** Upstream `ComfyUI`, `ComfyUI-GGUF`, and `ComfyUI-MMAudio` are pinned to exact git commits, but their `requirements.txt` files are resolved at install time against GPU-specific PyTorch/CUDA wheel indices rather than a repo-committed hash lock file.
- **Localhost compromise:** Any local process running under your Windows user account can access local backends, `.env`, and `docker/data/webui.db`.

## Reporting a vulnerability

If you find a security issue in this repository, please open a private security advisory on GitHub (`https://github.com/adel-ozturk/local-ai-workstation/security/advisories/new`) rather than posting exploit details in a public issue.
