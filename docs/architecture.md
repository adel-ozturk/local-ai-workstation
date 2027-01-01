# Architecture and Repository Layout

## System Topology

The GPU-heavy engines run natively on Windows 11 (NVIDIA CUDA) to avoid WSL2 VRAM overhead. Supporting services run in 9 Docker containers across 7 dedicated networks (plus a bootstrap-only `bootstrap_net` used solely during `-BootstrapOnline`).

```mermaid
flowchart LR
  Client["Browser / Phone on LAN"] -->|"HTTPS + HTTP/3 :3000"| Caddy["caddy (edge_net)"]
  Caddy --> WebUI["open-webui (:8080, vram_arbitrator)"]

  subgraph Docker["Docker Desktop / WSL2 (9 containers, 7 networks)"]
    WebUI --> Docling["docling (:5001, rag_net internal)"]
    WebUI --> Speaches["speaches (:8000, voice_net internal)"]
    WebUI --> TTS["tts-router (:8001, voice_net internal)"]
    WebUI --> SearXNG["searxng (:8080, search_net)"]
    WebUI --> MCPWeb["mcp-web (:8002, mcp_web_net)"]
    WebUI --> MCPWs["mcp-workspace (:8002, mcp_workspace_net internal)"]
    WebUI --> Jupyter["jupyter (:8888, jupyter_sandbox internal)"]
  end

  subgraph Host["Windows 11 Host (NVIDIA CUDA)"]
    Ollama["Ollama (:11434)"]
    Llama["llama-server (:8085)"]
    Comfy["ComfyUI (:8188, ollama_vram_guard)"]
  end

  WebUI -->|"host.docker.internal"| Ollama
  WebUI -->|"host.docker.internal"| Llama
  WebUI -->|"host.docker.internal"| Comfy
  Comfy -->|"evict before render"| Ollama
  Comfy -->|"evict before render"| Llama
```

## Components

- **Native Windows:**
  - Ollama (`:11434`) for daily chat models and RAG embeddings
  - `llama-server` (`:8085`) in router mode for `qwen4-35b-a3b` (sleeps to 0 MiB VRAM after 5 minutes idle)
  - ComfyUI (`:8188`) with `ollama_vram_guard` for image generation, image editing, and video+audio generation
- **Docker Desktop (9 containers, 7 networks; sum of per-container limits: `9,280 MiB` / `9.06 GiB`):**
  - `caddy` (`edge_net`, `:3000` TCP/UDP, TLS 1.3 + HTTP/3)
  - `open-webui` (all 7 networks, `:8080`, `vram_arbitrator` v1.3.0, BM25 tool search, built-in tool approvals)
  - `docling` (`rag_net`, `internal: true`, `:5001`)
  - `speaches` (`voice_net`, `internal: true`, `:8000`, Faster-Whisper INT8 + Kokoro-82M)
  - `tts-router` (`voice_net`, `internal: true`, `:8001`, `lingua-language-detector==2.2.0` + Piper ONNX)
  - `searxng` (`search_net`, `:8080`)
  - `mcp-web` (`mcp_web_net`, `:8002/mcp`, 3 tools: `fetch_webpage_text`, `calculate_math`, `get_current_datetime`, no `/workspace` mount)
  - `mcp-workspace` (`mcp_workspace_net`, `internal: true`, `:8002/mcp`, 4 tools: list/read/write/search `/workspace`, no internet)
  - `jupyter` (`jupyter_sandbox`, `internal: true`, `:8888`, admin-only Python execution)

## Repository Layout

```text
local-ai-workstation/
├── README.md
├── SECURITY.md
├── CHANGELOG.md
├── llms.txt
├── AGENTS.md / CLAUDE.md
├── pyproject.toml
├── .github/
│   ├── dependabot.yml
│   ├── pip-audit-exceptions.json
│   └── workflows/ci.yml
├── benchmarks/results/
├── docs/
│   ├── architecture.md
│   ├── setup.md
│   ├── vram-notes.md
│   ├── troubleshooting.md
│   ├── model-licenses.md
│   └── upgrade-1.4-to-1.5.md
├── skills/local-ai-workstation/
│   ├── SKILL.md
│   └── references/{modules.md,hardware-tiers.md,model-guide.md,model-catalog.json,troubleshooting-playbook.md}
├── scripts/
│   ├── Common.psm1
│   ├── Setup-AI-Workstation.ps1
│   ├── Probe-Hardware.ps1
│   ├── Get-CuratedModels.ps1
│   ├── Install-Prereqs.ps1
│   ├── Init-StackConfig.ps1
│   ├── Install-ModuleAssets.ps1
│   ├── Start-AI-Stack.ps1
│   ├── Stop-AI-Stack.ps1
│   ├── Test-AI-Stack.ps1
│   ├── Uninstall-AI-Stack.ps1
│   ├── Measure-Stack.ps1
│   ├── harden_firewall.ps1
│   └── maintain/{update_catalog_hashes.py,run_pip_audit.py}
├── llama-server/
├── ollama/
├── docker/
│   ├── docker-compose.yml
│   ├── docker-compose.bootstrap.yml
│   ├── docker-compose.localhost.yml
│   ├── docker-compose.lowram.yml
│   ├── sync_webui_config.py
│   ├── filters/vram_arbitrator.py
│   ├── jupyter/{Dockerfile,requirements.in,requirements.txt}
│   ├── mcp-tools/{Dockerfile,requirements.in,requirements.txt,server.py}
│   └── tts-router/{Dockerfile,requirements.in,requirements.txt,app.py}
├── comfyui/
│   ├── custom_nodes/ollama_vram_guard/__init__.py
│   └── workflows/
└── tests/
    ├── ci/{docker-compose.ci.yml,fake_ollama.py,run_integration_test.py}
    └── test_*.py, test_scripts.ps1
```
