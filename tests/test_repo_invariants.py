import json
import os
from pathlib import Path

import yaml
from conftest import REPO_ROOT, resolve_repo_path


def test_modelfiles_do_not_self_reference():
    qwen_mf = resolve_repo_path("ollama/Modelfile.qwen35-64k").read_text(encoding="utf-8")
    assert qwen_mf.splitlines()[0].strip() == "FROM qwen3.5:9b"

    voice_mf = resolve_repo_path("ollama/Modelfile.gemma4-voice-e4b").read_text(encoding="utf-8")
    assert voice_mf.splitlines()[0].strip() == "FROM gemma4:e4b"

    voice_e2b = resolve_repo_path("ollama/Modelfile.gemma4-voice-e2b").read_text(encoding="utf-8")
    assert voice_e2b.splitlines()[0].strip() == "FROM gemma4:e2b"
    assert "PARAMETER top_k 64" in voice_e2b
    assert "SYSTEM " in voice_e2b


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
    # Disableable env vars must use ${VAR-default} (no colon) so empty .env values stay empty.
    for expr in (
        "${CONTENT_EXTRACTION_ENGINE-docling}",
        "${RAG_EMBEDDING_ENGINE-ollama}",
        "${AUDIO_STT_ENGINE-openai}",
        "${AUDIO_TTS_ENGINE-openai}",
        "${RAG_RERANKING_MODEL-BAAI/bge-reranker-v2-m3}",
        "${COMFYUI_PIPELINES-z-image,chroma,qwen-edit,wan-video}",
    ):
        assert expr in compose, f"Missing no-colon default {expr} in docker-compose.yml"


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
    assert '`"$presetIni`"' in llama_script


def test_firewall_script_dynamic_ranges_and_ipv6_block():
    fw = resolve_repo_path("scripts/harden_firewall.ps1").read_text(encoding="utf-8")
    assert "[string]$LanSubnet" in fw
    assert "$blockedNonDockerRanges = Get-InverseIpv4Ranges $wslSubnets" in fw
    assert "::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff" in fw
    assert "Get-NetFirewallApplicationFilter" in fw
    assert "AI-Stack:" in fw
    assert "Invoke-FirewallRuleSync" in fw
    fw_mod = resolve_repo_path("scripts/Firewall.psm1").read_text(encoding="utf-8")
    assert "com.docker.backend.exe" not in fw_mod.split("function Get-FirewallExePatterns")[1].split("function Invoke-FirewallRuleSync")[0]
    assert "\\uv\\python\\" not in fw_mod.split("function Get-FirewallExePatterns")[1].split("function Invoke-FirewallRuleSync")[0]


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
            reqs = resolve_repo_path("docker/mcp-tools/requirements.txt").read_text(encoding="utf-8")
            assert "--require-hashes" in df
            assert "google-re2==" in reqs
            assert "chmod 0555 /app" in df
            assert "chmod 0444 /app/server.py" in df
            assert "chown mcpuser:mcpuser /workspace" in df
        if service == "tts-router":
            assert "--require-hashes" in df
        if service == "jupyter":
            assert "--require-hashes" in df
            assert "--ServerApp.token" not in df
            assert "sh -c" not in df
            assert "assert " not in df
            assert "CHANGE_ME" in df

    guard_py = resolve_repo_path("comfyui/custom_nodes/ollama_vram_guard/__init__.py").read_text(encoding="utf-8")
    assert "LLAMA_SERVER_KEY =" not in guard_py


def test_open_webui_persists_hf_home_in_data_volume():
    compose = resolve_repo_path("docker/docker-compose.yml").read_text(encoding="utf-8")
    assert "HF_HOME=/app/backend/data/cache/huggingface" in compose


def test_readme_supports_github_url_and_web_chat_ai():
    readme = resolve_repo_path("README.md").read_text(encoding="utf-8")
    assert "https://raw.githubusercontent.com/adel-ozturk/local-ai-workstation/main/skills/local-ai-workstation/SKILL.md" in readme
    assert "Setup-AI-Workstation.ps1" in readme
    assert "Web-chat" in readme or "web-chat" in readme
    skill = resolve_repo_path("skills/local-ai-workstation/SKILL.md").read_text(encoding="utf-8")
    assert "archive/refs/heads/main.zip" in skill
    assert "Setup-AI-Workstation.ps1" in skill


def test_ai_discovery_files_and_windows_ci_job():
    for rel in (
        "AGENTS.md",
        "CLAUDE.md",
        ".github/copilot-instructions.md",
        ".cursor/rules/local-ai-workstation.mdc",
        "scripts/Setup-AI-Workstation.ps1",
    ):
        p = resolve_repo_path(rel)
        assert p.is_file(), f"Missing expected file: {rel}"
        assert "Setup-AI-Workstation.ps1" in p.read_text(encoding="utf-8") or rel.endswith(".ps1")

    setup_doc = resolve_repo_path("docs/setup.md").read_text(encoding="utf-8")
    assert "Setup-AI-Workstation.ps1" in setup_doc.splitlines()[:10].__str__()

    ci_yml = resolve_repo_path(".github/workflows/ci.yml").read_text(encoding="utf-8")
    assert "runs-on: windows-latest" in ci_yml
    assert "powershell -NoProfile -ExecutionPolicy Bypass -File tests/test_scripts.ps1" in ci_yml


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


def test_compose_network_isolation_and_hardening():
    data = yaml.safe_load(resolve_repo_path("docker/docker-compose.yml").read_text(encoding="utf-8"))
    nets = data["networks"]
    assert "services_net" not in nets
    assert "mcp_net" not in nets
    assert set(nets.keys()) == {
        "edge_net",
        "rag_net",
        "voice_net",
        "search_net",
        "mcp_web_net",
        "mcp_workspace_net",
        "jupyter_sandbox",
    }
    for internal_net in ("rag_net", "voice_net", "mcp_workspace_net", "jupyter_sandbox"):
        assert nets[internal_net].get("internal") is True, f"{internal_net} must be internal: true"
    for external_net in ("edge_net", "search_net", "mcp_web_net"):
        assert not nets[external_net].get("internal", False), f"{external_net} must not be internal"

    services = data["services"]
    for name, svc in services.items():
        assert "ALL" in (svc.get("cap_drop") or []), f"{name} must drop ALL capabilities"
        assert "no-new-privileges:true" in (svc.get("security_opt") or []), f"{name} must set no-new-privileges:true"

    assert set(services["open-webui"]["networks"]) == set(nets.keys())
    assert services["docling"]["networks"] == ["rag_net"]
    assert services["speaches"]["networks"] == ["voice_net"]
    assert services["tts-router"]["networks"] == ["voice_net"]
    assert services["searxng"]["networks"] == ["search_net"]
    assert services["mcp-web"]["networks"] == ["mcp_web_net"]
    assert "volumes" not in services["mcp-web"]
    assert services["mcp-workspace"]["networks"] == ["mcp_workspace_net"]
    assert services["jupyter"]["networks"] == ["jupyter_sandbox"]
    assert services["caddy"]["networks"] == ["edge_net"]

    boot = yaml.safe_load(resolve_repo_path("docker/docker-compose.bootstrap.yml").read_text(encoding="utf-8"))
    assert "bootstrap_net" in boot["networks"]
    assert not boot["networks"]["bootstrap_net"].get("internal", False)
    assert "bootstrap_net" in boot["services"]["speaches"]["networks"]
    assert "bootstrap_net" in boot["services"]["docling"]["networks"]


def test_step30_catalog_entries_have_license():
    cat = json.loads(resolve_repo_path("skills/local-ai-workstation/references/model-catalog.json").read_text(encoding="utf-8"))
    missing: list[str] = []
    for m in cat["ollama"]["models"]:
        if not str(m.get("license") or "").strip():
            missing.append(f"ollama.models:{m['tag']}")
        if m["tag"].startswith("gemma4:") and m.get("license") != "Apache-2.0":
            missing.append(f"gemma4_outdated_license:{m['tag']}={m.get('license')}")
    for e in cat["ollama"]["embeddings"]:
        if not str(e.get("license") or "").strip():
            missing.append(f"ollama.embeddings:{e['tag']}")
    if not str(cat["heavy_llm"].get("license") or "").strip():
        missing.append("heavy_llm")
    for hf in cat["heavy_llm"]["qwen4_35b_a3b"]:
        if not str(hf.get("license") or "").strip():
            missing.append(f"heavy_llm.qwen4_35b_a3b:{hf.get('rel_path')}")
    for pv in cat["piper_voices"]:
        if not str(pv.get("license") or "").strip():
            missing.append(f"piper_voices:{pv['id']}")
    for k in ("license", "gguf_license", "mmaudio_license"):
        if not str(cat["comfyui_runtime"].get(k) or "").strip():
            missing.append(f"comfyui_runtime.{k}")
    for pid, pcfg in cat["comfyui_pipelines"].items():
        if not str(pcfg.get("license") or "").strip():
            missing.append(f"comfyui_pipelines:{pid}")
    assert missing == [], f"Catalog license issues: {missing}"


def test_no_private_workspace_leftovers():
    forbidden = (
        "Start-KI-Stack.ps1",
        "Stop-KI-Stack.ps1",
        "KI-Setup:",
        "open-webui\\docker-compose.yml",
        "open-webui/docker-compose.yml",
        "PUBLIC_AGENTS.md",
        "publish-github.ps1",
        "verify-truth.ps1",
        "audit-secrets.ps1",
        "hook-doc-sync.ps1",
        "whisper-dictation",
    )
    skip_dirs = {".git", ".venv", "__pycache__", ".pytest_cache", ".ruff_cache", "data", "state"}
    skip_files = {"tests/test_repo_invariants.py", ".github/workflows/ci.yml"}
    hits: list[str] = []
    for root, dirs, files in os.walk(REPO_ROOT):
        dirs[:] = [d for d in dirs if d not in skip_dirs]
        for fname in files:
            path = Path(root) / fname
            rel = str(path.relative_to(REPO_ROOT)).replace("\\", "/")
            if rel in skip_files or path.suffix.lower() in {".pyc", ".png", ".jpg", ".onnx", ".gguf"}:
                continue
            text = path.read_text(encoding="utf-8", errors="ignore")
            for needle in forbidden:
                if needle == "KI-Setup:" and rel in {
                    "scripts/Common.psm1",
                    "scripts/Firewall.psm1",
                    "scripts/harden_firewall.ps1",
                    "scripts/Uninstall-AI-Stack.ps1",
                    "tests/test_scripts.ps1",
                }:
                    continue
                if needle in text:
                    hits.append(f"{rel}: {needle}")
    assert hits == [], f"Private workspace leftovers found: {hits}"


def test_templates_use_lf_line_endings():
    for rel in (
        ".gitignore",
        "docker/.env.example",
        "docker/searxng/settings.yml.example",
        "docker/docker-compose.yml",
        "docker/docker-compose.bootstrap.yml",
        "docker/docker-compose.localhost.yml",
        "docker/docker-compose.lowram.yml",
    ):
        path = REPO_ROOT / rel
        if path.is_file():
            assert b"\r\n" not in path.read_bytes(), f"CRLF found in {rel}"


def test_skill_package_and_catalog_invariants():
    for agent_doc in ("AGENTS.md", "CLAUDE.md"):
        doc_txt = resolve_repo_path(agent_doc).read_text(encoding="utf-8")
        assert "skills/local-ai-workstation/SKILL.md" in doc_txt
        assert "publish-github.ps1" not in doc_txt

    skills_json = json.loads(resolve_repo_path(".agents/skills.json").read_text(encoding="utf-8"))
    assert any(e.get("path") == "skills" for e in skills_json.get("entries", []))

    skill_md = resolve_repo_path("skills/local-ai-workstation/SKILL.md").read_text(encoding="utf-8")
    assert skill_md.startswith("---\n")
    assert "name: local-ai-workstation" in skill_md
    assert "description:" in skill_md

    for ref in ("modules.md", "hardware-tiers.md", "model-guide.md", "model-catalog.json", "troubleshooting-playbook.md"):
        assert f"./references/{ref}" in skill_md
        resolve_repo_path(f"skills/local-ai-workstation/references/{ref}")

    catalog = json.loads(
        resolve_repo_path("skills/local-ai-workstation/references/model-catalog.json").read_text(encoding="utf-8")
    )
    assert catalog["schema_version"] == 3
    assert "/resolve/main/" not in json.dumps(catalog)
    assert {"ollama", "heavy_llm", "piper_voices", "comfyui_pipelines"}.issubset(catalog.keys())
    model_tags = {m["tag"] for m in catalog["ollama"]["models"]}
    embed_tags = {e["tag"] for e in catalog["ollama"]["embeddings"]}
    assert len(model_tags) >= 25
    assert len(embed_tags) >= 5
    for tier_name, tier_cfg in catalog["ollama"]["tiers"].items():
        for tag in tier_cfg["chat"]:
            assert tag in model_tags, f"Tier {tier_name} chat tag {tag!r} missing from ollama.models"
        assert tier_cfg["embed"] in embed_tags, f"Tier {tier_name} embed {tier_cfg['embed']!r} missing from ollama.embeddings"
        for role_name, picks in tier_cfg["role_picks"].items():
            for tag in picks:
                assert tag in model_tags, f"Tier {tier_name} role {role_name} tag {tag!r} missing from ollama.models"
    piper_langs = {v["lang"] for v in catalog["piper_voices"] if v.get("source") != "manual_or_community"}
    assert {"en", "de", "tr", "es", "fr", "it", "pl", "nl", "pt"}.issubset(piper_langs)
    for voice in catalog["piper_voices"]:
        if voice.get("source") != "manual_or_community":
            assert voice["onnx"]["url"].startswith("https://"), f"Piper voice {voice['id']} missing https URL"
            assert len(voice["onnx"]["sha256"]) == 64
            assert voice["onnx"]["size_bytes"] > 0
    for asset in catalog["heavy_llm"]["qwen4_35b_a3b"]:
        assert asset["url"].startswith("https://"), f"heavy_llm asset {asset['rel_path']} missing https URL"
        assert len(asset["sha256"]) == 64
        assert asset["size_bytes"] > 0
    for pipe_id, pipe_cfg in catalog["comfyui_pipelines"].items():
        wf_name = pipe_cfg["workflow"]
        resolve_repo_path(f"comfyui/workflows/{wf_name}")
        assert pipe_cfg["min_vram_gb"] >= 8, f"{pipe_id} missing valid min_vram_gb"
        for asset in pipe_cfg["assets"]:
            assert asset["url"].startswith("https://"), f"{pipe_id}:{asset['rel_path']} missing https URL"
            assert len(asset["sha256"]) == 64
            assert asset["size_bytes"] > 0
