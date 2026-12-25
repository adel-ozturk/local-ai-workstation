import json
import os
from pathlib import Path

from conftest import REPO_ROOT, resolve_repo_path


def test_modelfiles_do_not_self_reference():
    qwen_mf = resolve_repo_path("ollama/Modelfile.qwen35-64k").read_text(encoding="utf-8")
    assert qwen_mf.splitlines()[0].strip() == "FROM qwen3.5:9b"

    voice_mf = resolve_repo_path("ollama/Modelfile.gemma4-voice-e4b").read_text(encoding="utf-8")
    assert voice_mf.splitlines()[0].strip() == "FROM gemma4:e4b"


def test_compose_uses_relative_mounts_healthchecks_and_fail_fast_secrets():
    compose = resolve_repo_path("docker/docker-compose.yml").read_text(encoding="utf-8")
    assert "D:/AI" not in compose
    assert "D:\\AI" not in compose
    assert "./filters:/app/filters:ro" in compose
    assert "${WEBUI_SECRET_KEY:?" in compose
    assert "${JUPYTER_TOKEN:?" in compose
    assert "${LLAMA_SERVER_API_KEY:?" in compose
    assert "ENABLE_LOCAL_WEB_FETCH=False" in compose
    assert "ENABLE_RAG_LOCAL_WEB_FETCH=False" in compose
    assert "WEB_SEARCH_TRUST_ENV=False" in compose
    assert "read_only: true" in compose
    assert "healthcheck:" in compose


def test_caddyfile_omits_one_year_hsts_under_tls_internal():
    caddy = resolve_repo_path("docker/Caddyfile.example").read_text(encoding="utf-8")
    assert "max-age=31536000" not in caddy


def test_no_hardcoded_local_llama_key():
    roots = ["docker", "comfyui", "scripts", "llama-server"]
    skip_dirs = {"data", "speaches-cache", "docling-cache", "caddy", ".venv", "__pycache__", "logs"}
    exts = {".py", ".ps1", ".psm1", ".yml", ".yaml"}
    hits: list[str] = []
    for rel in roots:
        base = REPO_ROOT / rel
        if not base.is_dir():
            continue
        for root, dirs, files in os.walk(base):
            dirs[:] = [d for d in dirs if d not in skip_dirs]
            for fname in files:
                path = Path(root) / fname
                if path.suffix.lower() not in exts:
                    continue
                if "local-llama-key" in path.read_text(encoding="utf-8", errors="ignore"):
                    hits.append(str(path.relative_to(REPO_ROOT)))
    assert hits == []


def test_scripts_use_common_module_and_isolate_secrets():
    for rel in ("scripts/Start-AI-Stack.ps1", "scripts/Stop-AI-Stack.ps1", "llama-server/Start-LlamaServer.ps1"):
        script = resolve_repo_path(rel).read_text(encoding="utf-8")
        assert "Common.psm1" in script

    start_script = resolve_repo_path("scripts/Start-AI-Stack.ps1").read_text(encoding="utf-8")
    assert "Invoke-WithScopedEnv" in start_script
    assert "[switch]$Rebuild" in start_script

    llama_script = resolve_repo_path("llama-server/Start-LlamaServer.ps1").read_text(encoding="utf-8")
    assert "--api-key" not in llama_script
    assert "LLAMA_API_KEY" in llama_script


def test_firewall_script_dynamic_ranges_and_ipv6_block():
    fw = resolve_repo_path("scripts/harden_firewall.ps1").read_text(encoding="utf-8")
    assert "[string]$LanSubnet" in fw
    assert "$blockedNonDockerRanges = Get-InverseIpv4Ranges $wslSubnets" in fw
    assert "::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff" in fw
    assert "Get-NetFirewallApplicationFilter" in fw
    assert "AI-Stack:" in fw


def test_sync_script_loads_external_vram_arbitrator():
    sync_py = resolve_repo_path("docker/sync_webui_config.py").read_text(encoding="utf-8")
    assert "vram_arbitrator.py" in sync_py
    assert "VRAM_ARBITRATOR_CODE =" not in sync_py


def test_dockerfiles_hardening_and_pinning():
    for service in ("mcp-tools", "tts-router", "jupyter"):
        df = resolve_repo_path(f"docker/{service}/Dockerfile").read_text(encoding="utf-8")
        first_line = df.splitlines()[0].strip()
        assert first_line.startswith("FROM python:3.12")
        assert "@sha256:" in first_line
        if service == "mcp-tools":
            assert "google-re2==" in df
            assert "chmod 0555 /app" in df
            assert "chmod 0444 /app/server.py" in df
            assert "chown mcpuser:mcpuser /workspace" in df
        if service == "jupyter":
            assert "--ServerApp.token" not in df
            assert "sh -c" not in df
            assert "assert " not in df
            assert "CHANGE_ME" in df

    guard_py = resolve_repo_path("comfyui/custom_nodes/ollama_vram_guard/__init__.py").read_text(encoding="utf-8")
    assert "LLAMA_SERVER_KEY =" not in guard_py


def test_all_workflow_weights_documented_in_setup():
    setup_md = resolve_repo_path("docs/setup.md").read_text(encoding="utf-8")
    wf_dir = resolve_repo_path("comfyui/workflows/openwebui_z_image_turbo_api.json").parent
    missing: list[str] = []
    for wf_file in sorted(wf_dir.glob("*.json")):
        data = json.loads(wf_file.read_text(encoding="utf-8"))
        for node in data.values():
            for val in (node.get("inputs") or {}).values():
                if isinstance(val, str) and val.endswith((".safetensors", ".gguf")):
                    if val in setup_md:
                        continue
                    alt = (
                        val.replace("HighNoise", "{High,Low}Noise")
                        .replace("LowNoise", "{High,Low}Noise")
                        .replace("_high_noise", "_{high,low}_noise")
                        .replace("_low_noise", "_{high,low}_noise")
                    )
                    if alt not in setup_md:
                        missing.append(f"{wf_file.name}: {val}")
    assert missing == []


def test_templates_use_lf_line_endings():
    for rel in (
        ".gitignore",
        "docker/.env.example",
        "docker/searxng/settings.yml.example",
        "docker/docker-compose.yml",
    ):
        path = REPO_ROOT / rel
        if path.is_file():
            assert b"\r\n" not in path.read_bytes(), f"CRLF found in {rel}"
