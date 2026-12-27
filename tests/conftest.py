"""Shared module loader for unit tests."""

import importlib.util
import sys
from pathlib import Path
from types import ModuleType

REPO_ROOT = Path(__file__).resolve().parent.parent


def resolve_repo_path(rel: str) -> Path:
    norm = rel.replace("\\", "/")
    exact_map = {
        "docker/Caddyfile.example": "open-webui/Caddyfile",
        "scripts/Start-AI-Stack.ps1": "Start-KI-Stack.ps1",
        "scripts/Stop-AI-Stack.ps1": "Stop-KI-Stack.ps1",
        "scripts/harden_firewall.ps1": "harden_firewall.ps1",
        "AGENTS.md": "scripts/PUBLIC_AGENTS.md",
        "CLAUDE.md": "scripts/PUBLIC_AGENTS.md",
        ".github/copilot-instructions.md": "scripts/PUBLIC_AGENTS.md",
        ".cursor/rules/local-ai-workstation.mdc": "scripts/PUBLIC_AGENTS.md",
    }
    # In the private source workspace, prefer public equivalents over private maintainer AGENTS.md.
    if (REPO_ROOT / "open-webui").is_dir() and norm in exact_map:
        mapped = REPO_ROOT / exact_map[norm]
        if mapped.is_file():
            return mapped
    path = REPO_ROOT / rel
    if path.is_file():
        return path
    # Map remaining GitHub export paths back to live workspace layout when running inside source root.
    candidates: list[str] = []
    if norm in exact_map:
        candidates.append(exact_map[norm])
    if norm.startswith("docker/"):
        candidates.append("open-webui/" + norm[len("docker/"):])
    elif norm.startswith("comfyui/"):
        candidates.append("ComfyUI/" + norm[len("comfyui/"):])
    elif norm.startswith("ollama/"):
        candidates.append(norm[len("ollama/"):])
    for cand in candidates:
        cpath = REPO_ROOT / cand
        if cpath.is_file():
            return cpath
    raise FileNotFoundError(f"{rel} does not exist under {REPO_ROOT}")


def load_project_module(module_name: str, rel: str) -> ModuleType:
    path = resolve_repo_path(rel)
    spec = importlib.util.spec_from_file_location(module_name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f"Unable to load spec for {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module
