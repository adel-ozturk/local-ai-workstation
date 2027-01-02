"""Idempotent configuration sync for Open WebUI v0.14.0 SQLite config store.

Respects user edits via 3-way merge state stored in /app/backend/data/.ai-stack-sync.json
(with secret values hashed), merges stack-managed OpenAI/image/video/MCP connections
without overwriting user-added entries, and enforces security-locked settings.
"""

import argparse
import asyncio
import hashlib
import json
import os
import re
import sqlite3
import sys
import time
import uuid
from pathlib import Path
from typing import Any

if "/app/backend" not in sys.path:
    sys.path.insert(0, "/app/backend")

from open_webui.models.config import Config
from open_webui.utils.images.connections import PUBLIC_ACCESS_GRANTS, normalize_image_connection
from open_webui.utils.videos.connections import normalize_video_connection

WORKFLOWS_DIR = Path("/app/workflows")
SYNC_STATE_PATH = Path("/app/backend/data/.ai-stack-sync.json")

LLAMA_SERVER_OPENAI_URL = "http://host.docker.internal:8085/v1"
MANAGED_IMAGE_IDS = frozenset({"comfyui-zimage", "comfyui-zimage-gguf", "comfyui-chroma", "comfyui-qwen-edit"})
MANAGED_VIDEO_IDS = frozenset({"comfyui-video-14b"})
MANAGED_MCP_IDS = frozenset({"local-mcp-tools", "local-mcp-web", "local-mcp-workspace"})

SECURITY_LOCKED_KEYS = frozenset({
    "ui.enable_signup",
    "ui.default_user_role",
    "ui.enable_community_sharing",
    "user.permissions.features.code_interpreter",
    "code_execution.engine",
    "code_execution.jupyter.url",
    "code_execution.jupyter.auth",
    "code_execution.jupyter.auth_token",
    "code_interpreter.jupyter.url",
    "code_interpreter.jupyter.auth",
    "code_interpreter.jupyter.auth_token",
    "web.loader.ssl_verification",
    "web.search.trust_env",
    "chat.tool_permissions.enable",
    "chat.tool_permissions.auto.enable",
    "tool_server.connections",
})

DEFAULT_MODULES = (
    "core",
    "rag",
    "search",
    "heavy-llm",
    "voice",
    "media",
    "sandbox",
    "lan-https",
)
DEFAULT_COMFYUI_PIPELINES = ("z-image", "chroma", "qwen-edit", "wan-video")
DEFAULT_VOICE_LANGUAGES = ("de", "en", "tr")
DEFAULT_HEAVY_LLM_PRESETS = ("qwen4-35b-a3b", "qwen4-35b-a3b-32k")


def _parse_csv_env(name: str, default: tuple[str, ...]) -> list[str]:
    raw = os.environ.get(name)
    if raw is None or not raw.strip():
        return list(default)
    return [item.strip().lower() for item in raw.split(",") if item.strip()]


def _enabled_modules() -> set[str]:
    mods = set(_parse_csv_env("AI_STACK_MODULES", DEFAULT_MODULES))
    mods.add("core")
    return mods


def _load_wf(filename: str) -> str:
    return json.dumps(
        json.loads((WORKFLOWS_DIR / filename).read_text(encoding="utf-8")),
        separators=(",", ":"),
    )


def _load_vram_arbitrator_code() -> str:
    candidates = [
        Path("/app/filters/vram_arbitrator.py"),
        Path(__file__).resolve().parent / "filters" / "vram_arbitrator.py",
    ]
    for path in candidates:
        if path.is_file():
            return path.read_text(encoding="utf-8")
    raise FileNotFoundError(
        "vram_arbitrator.py not found in /app/filters or alongside sync_webui_config.py"
    )


def _require_env(var_name: str, label: str) -> str:
    val = os.environ.get(var_name, "").strip()
    if not val or val.startswith(("REPLACE_WITH_", "CHANGE_ME")):
        raise RuntimeError(f"{var_name} ({label}) must be set to a non-placeholder value.")
    return val


def _is_secret_key(key: str) -> bool:
    low = key.lower()
    return any(tok in low for tok in ("token", "key", "secret", "password"))


def _encode_state_value(key: str, val: Any) -> Any:
    if _is_secret_key(key):
        raw = json.dumps(val, sort_keys=True, separators=(",", ":")).encode("utf-8")
        return {"__sha256__": hashlib.sha256(raw).hexdigest()}
    return val


def _load_sync_state(state_path: Path | None = None) -> dict[str, Any]:
    path = state_path or SYNC_STATE_PATH
    if not path.is_file():
        return {"schema_version": 1, "keys": {}, "models": {}}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            data.setdefault("schema_version", 1)
            data.setdefault("keys", {})
            data.setdefault("models", {})
            return data
    except Exception:
        pass
    return {"schema_version": 1, "keys": {}, "models": {}}


def _save_sync_state(state: dict[str, Any], state_path: Path | None = None) -> None:
    path = state_path or SYNC_STATE_PATH
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8", newline="\n")
    except OSError:
        pass


def _merge_openai_providers(
    existing_urls: list[str],
    existing_keys: list[str],
    existing_configs: dict[str, Any],
    heavy_llm_enabled: bool,
    llama_api_key: str,
) -> tuple[bool, list[str], list[str], dict[str, Any]]:
    """Merge the stack's llama-server provider without disturbing user-added OpenAI providers."""
    urls = list(existing_urls or [])
    keys = list(existing_keys or [])
    configs = dict(existing_configs or {})
    while len(keys) < len(urls):
        keys.append("")

    entries: list[tuple[str, str, dict[str, Any]]] = []
    stack_idx: int | None = None
    for idx, url in enumerate(urls):
        cfg = dict(configs.get(str(idx)) or {})
        if isinstance(url, str) and url.rstrip("/") == LLAMA_SERVER_OPENAI_URL.rstrip("/"):
            stack_idx = len(entries)
            continue
        entries.append((url, keys[idx], cfg))

    if heavy_llm_enabled:
        stack_cfg = {
            "enable": True,
            "tags": [{"name": "llama-server"}],
            "prefix_id": "",
            "model_ids": [],
            "connection_type": "local",
            "auth_type": "bearer",
        }
        insert_at = stack_idx if stack_idx is not None else 0
        entries.insert(insert_at, (LLAMA_SERVER_OPENAI_URL, llama_api_key, stack_cfg))

    new_urls = [e[0] for e in entries]
    new_keys = [e[1] for e in entries]
    new_configs = {str(i): e[2] for i, e in enumerate(entries)}
    openai_enable = bool(new_urls)
    return openai_enable, new_urls, new_keys, new_configs


async def sync(reset_managed: bool = False, state_path: Path | None = None) -> None:
    modules = _enabled_modules()
    rag_enabled = "rag" in modules
    search_enabled = "search" in modules
    heavy_llm_enabled = "heavy-llm" in modules
    voice_enabled = "voice" in modules
    media_enabled = "media" in modules
    sandbox_enabled = "sandbox" in modules

    jupyter_token = (
        _require_env("CODE_INTERPRETER_JUPYTER_AUTH_TOKEN", "sourced from JUPYTER_TOKEN")
        if sandbox_enabled
        else ""
    )
    llama_api_key = (
        _require_env("OPENAI_API_KEY", "sourced from LLAMA_SERVER_API_KEY")
        if heavy_llm_enabled
        else ""
    )

    pipelines = _parse_csv_env("COMFYUI_PIPELINES", DEFAULT_COMFYUI_PIPELINES) if media_enabled else []
    voice_languages = _parse_csv_env("VOICE_LANGUAGES", DEFAULT_VOICE_LANGUAGES)
    rag_embedding_model = os.environ.get("RAG_EMBEDDING_MODEL", "").strip() or "bge-m3:latest"
    if "RAG_RERANKING_MODEL" in os.environ:
        rag_reranking_model = os.environ["RAG_RERANKING_MODEL"].strip()
    else:
        rag_reranking_model = "BAAI/bge-reranker-v2-m3"
    low_ram_mode = os.environ.get("LOW_RAM_MODE", "").strip().lower() in ("1", "true", "yes")
    if low_ram_mode:
        rag_reranking_model = ""
    raw_hybrid = os.environ.get("ENABLE_RAG_HYBRID_SEARCH")
    if raw_hybrid is not None:
        rag_hybrid_enabled = raw_hybrid.strip().lower() in ("1", "true", "yes")
    else:
        rag_hybrid_enabled = bool(rag_reranking_model)
    voice_model_id = os.environ.get("VOICE_MODEL_ID", "gemma4-voice:e4b").strip()
    heavy_llm_presets = _parse_csv_env("HEAVY_LLM_PRESETS", DEFAULT_HEAVY_LLM_PRESETS)
    raw_chat_models = os.environ.get("CHAT_MODELS", "")
    chat_models = [m.strip() for m in raw_chat_models.split(",") if m.strip()]

    state = _load_sync_state(state_path)
    state_keys: dict[str, Any] = state["keys"]

    # 1. Dedicated image connections (only for enabled ComfyUI pipelines; preserve user-added connections).
    stack_img_conns: list[dict] = []
    default_img_model = ""
    default_edit_model = ""
    has_img_gen = False
    has_img_edit = False

    if "z-image" in pipelines:
        stack_img_conns.append(
            normalize_image_connection({
                "id": "comfyui-zimage",
                "name": "ComfyUI Z-Image-Turbo (Fast, 8 Steps)",
                "type": "comfyui",
                "url": "http://host.docker.internal:8188",
                "key": "",
                "config": {
                    "enable": True,
                    "auth_type": "none",
                    "capabilities": {"image_generation": True, "image_edit": False},
                    "model_ids": ["z_image_turbo_bf16.safetensors"],
                    "access_grants": PUBLIC_ACCESS_GRANTS,
                    "size": "1024x1024",
                    "steps": 8,
                    "workflow": _load_wf("openwebui_z_image_turbo_api.json"),
                    "nodes": [
                        {"type": "prompt", "key": "text", "node_ids": ["4"]},
                        {"type": "width", "key": "width", "node_ids": ["6"]},
                        {"type": "height", "key": "height", "node_ids": ["6"]},
                        {"type": "n", "key": "batch_size", "node_ids": ["6"]},
                        {"type": "steps", "key": "steps", "node_ids": ["7"]},
                        {"type": "seed", "key": "seed", "node_ids": ["7"]},
                    ],
                },
            })
        )
        has_img_gen = True
        if not default_img_model:
            default_img_model = "comfyui-zimage:z_image_turbo_bf16.safetensors"

    if "z-image-gguf" in pipelines:
        stack_img_conns.append(
            normalize_image_connection({
                "id": "comfyui-zimage-gguf",
                "name": "ComfyUI Z-Image-Turbo GGUF (8 GB VRAM, 8 Steps)",
                "type": "comfyui",
                "url": "http://host.docker.internal:8188",
                "key": "",
                "config": {
                    "enable": True,
                    "auth_type": "none",
                    "capabilities": {"image_generation": True, "image_edit": False},
                    "model_ids": ["z-image-turbo-Q4_K_M.gguf"],
                    "access_grants": PUBLIC_ACCESS_GRANTS,
                    "size": "1024x1024",
                    "steps": 8,
                    "workflow": _load_wf("openwebui_z_image_turbo_gguf_api.json"),
                    "nodes": [
                        {"type": "prompt", "key": "text", "node_ids": ["4"]},
                        {"type": "width", "key": "width", "node_ids": ["6"]},
                        {"type": "height", "key": "height", "node_ids": ["6"]},
                        {"type": "n", "key": "batch_size", "node_ids": ["6"]},
                        {"type": "steps", "key": "steps", "node_ids": ["7"]},
                        {"type": "seed", "key": "seed", "node_ids": ["7"]},
                    ],
                },
            })
        )
        has_img_gen = True
        if not default_img_model:
            default_img_model = "comfyui-zimage-gguf:z-image-turbo-Q4_K_M.gguf"

    if "chroma" in pipelines:
        stack_img_conns.append(
            normalize_image_connection({
                "id": "comfyui-chroma",
                "name": "ComfyUI Chroma1-HD (Detail, 20 Steps)",
                "type": "comfyui",
                "url": "http://host.docker.internal:8188",
                "key": "",
                "config": {
                    "enable": True,
                    "auth_type": "none",
                    "capabilities": {"image_generation": True, "image_edit": False},
                    "model_ids": ["Chroma1-HD-Q4_K_M.gguf"],
                    "access_grants": PUBLIC_ACCESS_GRANTS,
                    "size": "1024x1024",
                    "steps": 20,
                    "workflow": _load_wf("openwebui_chroma1_hd_api.json"),
                    "nodes": [
                        {"type": "prompt", "key": "text", "node_ids": ["5"]},
                        {"type": "negative_prompt", "key": "text", "node_ids": ["6"]},
                        {"type": "width", "key": "width", "node_ids": ["7"]},
                        {"type": "height", "key": "height", "node_ids": ["7"]},
                        {"type": "n", "key": "batch_size", "node_ids": ["7"]},
                        {"type": "steps", "key": "steps", "node_ids": ["8"]},
                        {"type": "seed", "key": "seed", "node_ids": ["8"]},
                    ],
                },
            })
        )
        has_img_gen = True
        if not default_img_model:
            default_img_model = "comfyui-chroma:Chroma1-HD-Q4_K_M.gguf"

    if "qwen-edit" in pipelines:
        stack_img_conns.append(
            normalize_image_connection({
                "id": "comfyui-qwen-edit",
                "name": "ComfyUI Qwen-Image-Edit (4-Step Edit)",
                "type": "comfyui",
                "url": "http://host.docker.internal:8188",
                "key": "",
                "config": {
                    "enable": True,
                    "auth_type": "none",
                    "capabilities": {"image_generation": False, "image_edit": True},
                    "model_ids": ["Qwen_Image_Edit-Q4_K_M.gguf"],
                    "access_grants": PUBLIC_ACCESS_GRANTS,
                    "edit_size": "1024x1024",
                    "edit_workflow": _load_wf("openwebui_qwen_image_edit_api.json"),
                    "edit_nodes": [
                        {"type": "image", "key": "image", "node_ids": ["6"]},
                        {"type": "prompt", "key": "prompt", "node_ids": ["8"]},
                        {"type": "seed", "key": "seed", "node_ids": ["11"]},
                    ],
                },
            })
        )
        has_img_edit = True
        default_edit_model = "comfyui-qwen-edit:Qwen_Image_Edit-Q4_K_M.gguf"

    existing_img_conns = await Config.get("images.connections", []) or []
    user_img_conns = [c for c in existing_img_conns if c.get("id") not in MANAGED_IMAGE_IDS]
    img_conns = stack_img_conns + user_img_conns
    any_img_gen = has_img_gen or bool(user_img_conns)

    # 2. ComfyUI video connection (preserve user-added video connections).
    stack_vid_conns: list[dict] = []
    default_vid_model = ""
    if "wan-video" in pipelines:
        stack_vid_conns.append(
            normalize_video_connection({
                "id": "comfyui-video-14b",
                "name": "ComfyUI Wan 2.2 14B MoE + Audio (960x544, 5s)",
                "type": "comfyui",
                "url": "http://host.docker.internal:8188",
                "key": "",
                "config": {
                    "enable": True,
                    "auth_type": "none",
                    "model_ids": ["Wan2.2-T2V-A14B-Q4_K_M"],
                    "access_grants": PUBLIC_ACCESS_GRANTS,
                    "size": "960x544",
                    "seconds": 5,
                    "fps": 16.0,
                    "workflow": _load_wf("openwebui_wan22_14b_video_api.json"),
                    "nodes": [
                        {"type": "prompt", "key": "text", "node_ids": ["8"]},
                        {"type": "prompt", "key": "prompt", "node_ids": ["22"]},
                        {"type": "negative_prompt", "key": "text", "node_ids": ["9"]},
                        {"type": "width", "key": "width", "node_ids": ["10"]},
                        {"type": "height", "key": "height", "node_ids": ["10"]},
                        {"type": "length", "key": "length", "node_ids": ["10"]},
                        {"type": "seed", "key": "noise_seed", "node_ids": ["11"]},
                        {"type": "seed", "key": "seed", "node_ids": ["22"]},
                        {"type": "fps", "key": "fps", "node_ids": ["18"]},
                        {"type": "fps", "key": "video_fps", "node_ids": ["22"]},
                    ],
                },
            })
        )
        default_vid_model = "comfyui-video-14b:Wan2.2-T2V-A14B-Q4_K_M"

    existing_vid_conns = await Config.get("videos.connections", []) or []
    user_vid_conns = [c for c in existing_vid_conns if c.get("id") not in MANAGED_VIDEO_IDS]
    vid_conns = stack_vid_conns + user_vid_conns

    # 3. Split Streamable-HTTP MCP tool servers (admin-only: access_grants=[]).
    existing_tools = await Config.get("tool_server.connections", []) or []
    other_tools = [
        t for t in existing_tools
        if (t.get("info") or {}).get("id") not in MANAGED_MCP_IDS
    ]
    if sandbox_enabled:
        local_mcp_web = {
            "url": "http://mcp-web:8002/mcp",
            "path": "",
            "type": "mcp",
            "auth_type": "none",
            "forward_cookies": False,
            "headers": {},
            "key": "",
            "config": {
                "enable": True,
                "access_grants": [],
                "function_name_filter_list": "",
            },
            "info": {
                "id": "local-mcp-web",
                "name": "Local MCP Web & Utility Tools (Web, Time, Math)",
                "description": "Local MCP server for public web fetch, datetime, and math (no /workspace access)",
            },
        }
        local_mcp_workspace = {
            "url": "http://mcp-workspace:8002/mcp",
            "path": "",
            "type": "mcp",
            "auth_type": "none",
            "forward_cookies": False,
            "headers": {},
            "key": "",
            "config": {
                "enable": True,
                "access_grants": [],
                "function_name_filter_list": "",
            },
            "info": {
                "id": "local-mcp-workspace",
                "name": "Local MCP Workspace Tools (Offline /workspace)",
                "description": "Air-gapped local MCP server for /workspace file tools (admin-only, no internet)",
            },
        }
        tool_connections = [local_mcp_web, local_mcp_workspace] + other_tools
    else:
        tool_connections = other_tools

    # 4. Merge OpenAI providers (preserve user-added providers and re-index api_configs).
    openai_enable, openai_urls, openai_keys, openai_configs = _merge_openai_providers(
        existing_urls=await Config.get("openai.api_base_urls", []) or [],
        existing_keys=await Config.get("openai.api_keys", []) or [],
        existing_configs=await Config.get("openai.api_configs", {}) or {},
        heavy_llm_enabled=heavy_llm_enabled,
        llama_api_key=llama_api_key,
    )

    # 5. User permissions: code_interpreter is always security-locked to False.
    perms = dict(await Config.get("user.permissions") or {})
    features = dict(perms.get("features") or {})
    features["video_generation"] = bool(vid_conns)
    features["image_generation"] = bool(any_img_gen)
    features["web_search"] = search_enabled
    features["code_interpreter"] = False
    perms["features"] = features

    single_lang_default_voice = {
        "es": "davefx",
        "fr": "siwis",
        "it": "paola",
        "pl": "gosia",
        "nl": "pim",
        "pt": "faber",
    }
    existing_tts_voice = await Config.get("audio.tts.voice")
    if existing_tts_voice:
        tts_voice = existing_tts_voice
    elif len(voice_languages) == 1 and voice_languages[0] in single_lang_default_voice:
        tts_voice = single_lang_default_voice[voice_languages[0]]
    else:
        tts_voice = "auto"

    always_loaded: list[str] = []
    if any_img_gen:
        always_loaded.append("generate_image")
    if vid_conns:
        always_loaded.append("generate_video")
    if search_enabled:
        always_loaded.append("search_web")
    if sandbox_enabled:
        always_loaded.extend(["fetch_webpage_text", "calculate_math", "get_current_datetime"])

    desired: dict[str, Any] = {
        # Auth and privacy (security-locked)
        "ui.enable_signup": False,
        "ui.default_user_role": "pending",
        "ui.enable_community_sharing": False,
        "auth.admin.show": False,
        # Merged OpenAI providers
        "openai.enable": openai_enable,
        "openai.api_base_urls": openai_urls,
        "openai.api_keys": openai_keys,
        "openai.api_configs": openai_configs,
        # Ollama and background task tuning
        "ollama.enable": True,
        "ollama.base_urls": ["http://host.docker.internal:11434"],
        "system_model.default": "",
        "system_model.follow_up.enable": False,
        "system_model.title.enable": False,
        "system_model.tags.enable": False,
        "system_model.query.retrieval.enable": rag_enabled,
        "system_model.query.search.enable": search_enabled,
        "system_model.voice.prompt.enable": False,
        # Web loader guardrails
        "web.search.enable": search_enabled,
        "web.search.trust_env": False,
        "web.loader.ssl_verification": True,
        # Air-gapped Jupyter code execution
        "code_execution.enable": sandbox_enabled,
        "code_interpreter.enable": sandbox_enabled,
        # MCP tool servers and built-in tool approvals
        "tool_server.connections": tool_connections,
        "chat.tool_permissions.enable": True,
        "chat.tool_permissions.auto.enable": True,
        # BM25 tool search
        "chat.tool_search.enable": True,
        "chat.tool_search.engine": "bm25",
        "chat.tool_search.defer_builtin_tools": True,
        "chat.tool_search.always_loaded": always_loaded,
        # Image generation and editing
        "image_generation.enable": any_img_gen,
        "image_generation.prompt.enable": False,
        "images.edit.enable": has_img_edit,
        "images.connections": img_conns,
        "image_generation.default_model": default_img_model,
        "images.edit.default_model": default_edit_model,
        # Video generation
        "video_generation.enable": bool(vid_conns),
        "videos.connections": vid_conns,
        "video_generation.default_model": default_vid_model,
        "user.permissions": perms,
    }

    if rag_enabled:
        desired.update({
            "rag.content_extraction_engine": "docling",
            "rag.docling_server_url": "http://docling:5001",
            "rag.embedding_engine": "ollama",
            "rag.embedding_model": rag_embedding_model,
            "rag.embedding_batch_size": 16,
            "rag.enable_hybrid_search": rag_hybrid_enabled,
            "rag.enable_hybrid_search_enriched_texts": rag_hybrid_enabled,
            "rag.reranking_model": rag_reranking_model,
            "rag.text_splitter": "character",
            "rag.enable_markdown_header_text_splitter": True,
            "rag.chunk_size": 1200,
            "rag.chunk_overlap": 180,
            "rag.top_k": 20,
            "rag.top_k_reranker": 5,
            "rag.relevance_threshold": 0.18,
            "rag.youtube_loader_language": voice_languages,
        })
    else:
        desired.update({
            "rag.content_extraction_engine": "",
            "rag.embedding_engine": "",
            "rag.embedding_model": "",
            "rag.enable_hybrid_search": False,
            "rag.reranking_model": "",
        })

    if search_enabled:
        desired.update({
            "web.search.engine": "searxng",
            "web.search.searxng_query_url": "http://searxng:8080/search?q=<query>&format=json",
            "web.search.result_count": 5,
        })

    if voice_enabled:
        desired.update({
            "audio.stt.engine": "openai",
            "audio.stt.openai.api_base_url": "http://speaches:8000/v1",
            "audio.stt.openai.api_key": "local-key",
            "audio.stt.model": "Systran/faster-whisper-base",
            "audio.tts.engine": "openai",
            "audio.tts.openai.api_base_url": "http://tts-router:8001/v1",
            "audio.tts.openai.api_key": "local-key",
            "audio.tts.model": "auto-de-en-tr",
            "audio.tts.voice": tts_voice,
            "audio.tts.split_on": "punctuation",
        })
    else:
        desired.update({
            "audio.stt.engine": "",
            "audio.tts.engine": "",
        })

    if sandbox_enabled:
        desired.update({
            "code_execution.engine": "pyodide",
            "code_execution.jupyter.url": "",
            "code_execution.jupyter.auth": "none",
            "code_execution.jupyter.auth_token": "",
            "code_interpreter.engine": "jupyter",
            "code_interpreter.jupyter.url": "http://jupyter:8888",
            "code_interpreter.jupyter.auth": "token",
            "code_interpreter.jupyter.auth_token": jupyter_token,
            "code_interpreter.jupyter.timeout": 120,
        })

    # Keys that are already merged structurally and must always be written back.
    always_merged_keys = {
        "openai.enable",
        "openai.api_base_urls",
        "openai.api_keys",
        "openai.api_configs",
        "images.connections",
        "videos.connections",
        "user.permissions",
    }

    updates: dict[str, Any] = {}
    kept_keys: list[str] = []
    for key, val in desired.items():
        if reset_managed or key in SECURITY_LOCKED_KEYS or key in always_merged_keys:
            updates[key] = val
            state_keys[key] = _encode_state_value(key, val)
            continue

        if key not in state_keys:
            updates[key] = val
            state_keys[key] = _encode_state_value(key, val)
            continue

        current_val = await Config.get(key)
        encoded_current = _encode_state_value(key, current_val)
        if encoded_current == state_keys[key]:
            updates[key] = val
            state_keys[key] = _encode_state_value(key, val)
        else:
            kept_keys.append(key)
            print(f"[KEEP] {key}")

    await Config.upsert(updates)

    qwen4_meta = {
        "capabilities": {
            "vision": True,
            "file_upload": True,
            "web_search": search_enabled,
            "image_generation": any_img_gen,
            "code_interpreter": sandbox_enabled,
            "builtin_tools": True,
            "usage": True,
        }
    }
    sqlite_results: list[bool] = []
    if voice_enabled and voice_model_id and "voice" in voice_model_id.lower():
        sqlite_results.append(
            _sync_model_preset(
                model_id=voice_model_id,
                param_updates={"think": False, "num_predict": 180, "keep_alive": "30m"},
                default_description="Fast live voice model (think=false, tools disabled)",
                grant_public=True,
                meta_updates={
                    "capabilities": {
                        "vision": True,
                        "file_upload": True,
                        "web_search": False,
                        "image_generation": False,
                        "code_interpreter": False,
                        "builtin_tools": False,
                        "usage": True,
                    }
                },
                sync_state=state,
                reset_managed=reset_managed,
            )
        )
    if heavy_llm_enabled:
        if "qwen4-35b-a3b" in heavy_llm_presets:
            sqlite_results.append(
                _sync_model_preset(
                    model_id="qwen4-35b-a3b",
                    param_updates={"temperature": 0.6, "top_p": 0.95, "top_k": 20},
                    default_description="Qwen4-35B-A3B UD-IQ4_XS (llama-server router, 16k, MTP + NVMe Engram)",
                    grant_public=True,
                    meta_updates=qwen4_meta,
                    sync_state=state,
                    reset_managed=reset_managed,
                )
            )
        if "qwen4-35b-a3b-32k" in heavy_llm_presets:
            sqlite_results.append(
                _sync_model_preset(
                    model_id="qwen4-35b-a3b-32k",
                    param_updates={"temperature": 0.6, "top_p": 0.95, "top_k": 20},
                    default_description="Qwen4-35B-A3B UD-IQ4_XS (llama-server router, 32k, MTP + NVMe Engram)",
                    grant_public=True,
                    meta_updates=qwen4_meta,
                    sync_state=state,
                    reset_managed=reset_managed,
                )
            )

    # Step 20: create saved rows with public read grant (first creation only) for installed chat models
    for cm in chat_models:
        if cm == voice_model_id:
            continue
        sqlite_results.append(
            _sync_model_preset(
                model_id=cm,
                param_updates={},
                default_description=f"Local Ollama chat model ({cm})",
                grant_public=True,
                meta_updates={},
                sync_state=state,
                reset_managed=reset_managed,
            )
        )

    if heavy_llm_enabled or media_enabled:
        sqlite_results.append(_sync_vram_arbitrator_filter())
    else:
        _deactivate_vram_arbitrator_filter()

    _save_sync_state(state, state_path)

    if all(sqlite_results):
        print(
            f"[OK] Synced {len(updates)} Open WebUI config keys "
            f"(kept={len(kept_keys)}, modules={','.join(sorted(modules))}, "
            f"image_conns={len(img_conns)}, video_conns={len(vid_conns)})"
        )
    else:
        print(
            f"[OK] Synced {len(updates)} Open WebUI config keys "
            "(SQLite model presets and vram_arbitrator filter deferred until first admin account is created)"
        )


def _merge_preset_dict(
    current: dict[str, Any],
    desired: dict[str, Any],
    last_applied: dict[str, Any],
    reset_managed: bool,
) -> tuple[dict[str, Any], dict[str, Any]]:
    merged = dict(current)
    new_applied = dict(last_applied)
    for k, v in desired.items():
        if isinstance(v, dict) and isinstance(merged.get(k), dict):
            sub_merged, sub_applied = _merge_preset_dict(
                merged[k], v, last_applied.get(k) if isinstance(last_applied.get(k), dict) else {}, reset_managed
            )
            merged[k] = sub_merged
            new_applied[k] = sub_applied
        elif reset_managed or k not in last_applied or merged.get(k) == last_applied[k]:
            merged[k] = v
            new_applied[k] = v
    return merged, new_applied


def _sync_model_preset(
    model_id: str,
    param_updates: dict,
    default_description: str,
    grant_public: bool = False,
    meta_updates: dict | None = None,
    db_path: str = "/app/backend/data/webui.db",
    sync_state: dict[str, Any] | None = None,
    reset_managed: bool = False,
) -> bool:
    """Idempotently upsert a model preset in Open WebUI's SQLite DB, respecting admin edits."""
    p = Path(db_path)
    if not p.is_file():
        return False
    conn = sqlite3.connect(str(p), timeout=30.0)
    try:
        cur = conn.cursor()
        admin_row = cur.execute(
            "SELECT id FROM user WHERE role='admin' ORDER BY created_at ASC LIMIT 1"
        ).fetchone()
        if not admin_row:
            return False
        admin_id = admin_row[0]
        ts = int(time.time())

        existing = cur.execute(
            "SELECT params, meta, is_active, version_id FROM model WHERE id=?", (model_id,)
        ).fetchone()
        prev_version_id = existing[3] if existing else None
        existing_params = json.loads(existing[0]) if (existing and existing[0]) else {}
        existing_meta = (
            json.loads(existing[1])
            if (existing and existing[1])
            else {
                "profile_image_url": None,
                "background_image_url": None,
                "description": default_description,
                "i18n": None,
                "capabilities": None,
                "knowledge": None,
                "subagents": None,
                "voice": None,
                "voice_avatar": None,
            }
        )

        model_state = ((sync_state or {}).get("models") or {}).get(model_id) or {}
        last_params = model_state.get("params") if isinstance(model_state.get("params"), dict) else {}
        last_meta = model_state.get("meta") if isinstance(model_state.get("meta"), dict) else {}

        params, applied_params = _merge_preset_dict(existing_params, param_updates, last_params, reset_managed)
        meta, applied_meta = _merge_preset_dict(existing_meta, meta_updates or {}, last_meta, reset_managed)

        if sync_state is not None:
            sync_state.setdefault("models", {})[model_id] = {
                "params": applied_params,
                "meta": applied_meta,
            }

        params_json = json.dumps(params, separators=(",", ":"))
        meta_json = json.dumps(meta, separators=(",", ":"))

        changed = (
            existing is None
            or params != existing_params
            or meta != existing_meta
            or existing[2] != 1
        )
        if changed:
            vid = str(uuid.uuid4())
            if existing:
                cur.execute(
                    "UPDATE model SET params=?, meta=?, is_active=1, updated_at=?, version_id=? WHERE id=?",
                    (params_json, meta_json, ts, vid, model_id),
                )
            else:
                cur.execute(
                    "INSERT INTO model (id, user_id, base_model_id, name, params, meta, updated_at, created_at, is_active, version_id) "
                    "VALUES (?, ?, NULL, ?, ?, ?, ?, ?, 1, ?)",
                    (model_id, admin_id, model_id, params_json, meta_json, ts, ts, vid),
                )
            snap = json.dumps(
                {"name": model_id, "base_model_id": None, "params": params, "meta": meta},
                separators=(",", ":"),
            )
            cur.execute(
                "INSERT OR IGNORE INTO model_history (id, model_id, parent_id, snapshot, user_id, commit_message, created_at) "
                "VALUES (?, ?, ?, ?, ?, NULL, ?)",
                (vid, model_id, prev_version_id, snap, admin_id, ts),
            )

        # Add public grant ONLY when the preset is first created (or --reset-managed),
        # so an admin removing public access sticks across restarts.
        if grant_public and (existing is None or reset_managed):
            grant = cur.execute(
                "SELECT id FROM access_grant WHERE resource_type='model' AND resource_id=? "
                "AND principal_type='user' AND principal_id='*'",
                (model_id,),
            ).fetchone()
            if not grant:
                cur.execute(
                    "INSERT INTO access_grant (id, resource_type, resource_id, principal_type, principal_id, permission, created_at) "
                    "VALUES (?, 'model', ?, 'user', '*', 'read', ?)",
                    (str(uuid.uuid4()), model_id, ts),
                )

        conn.commit()
        return True
    finally:
        conn.close()


def _sync_vram_arbitrator_filter(db_path: str = "/app/backend/data/webui.db") -> bool:
    """Idempotently install/update the global VRAM Arbitrator filter from filters/vram_arbitrator.py."""
    p = Path(db_path)
    if not p.is_file():
        return False
    filter_code = _load_vram_arbitrator_code()
    conn = sqlite3.connect(str(p), timeout=30.0)
    try:
        cur = conn.cursor()
        admin_row = cur.execute(
            "SELECT id FROM user WHERE role='admin' ORDER BY created_at ASC LIMIT 1"
        ).fetchone()
        if not admin_row:
            return False
        admin_id = admin_row[0]
        ts = int(time.time())
        ver_match = re.search(r"(?m)^version:\s*(\S+)", filter_code)
        filter_version = ver_match.group(1) if ver_match else "1.0.0"
        fid = "vram_arbitrator"
        meta = json.dumps(
            {
                "description": "Automatic VRAM arbitrator between Ollama, llama-server, and ComfyUI",
                "manifest": {
                    "title": "Automatic VRAM Arbitrator (Ollama <-> llama-server <-> ComfyUI)",
                    "version": filter_version,
                },
            },
            separators=(",", ":"),
        )
        existing = cur.execute(
            "SELECT name, type, content, meta, is_active, is_global FROM function WHERE id=?",
            (fid,),
        ).fetchone()
        desired = ("Automatic VRAM Arbitrator", "filter", filter_code, meta, 1, 1)
        if existing == desired:
            return True
        if existing:
            cur.execute(
                "UPDATE function SET name=?, type='filter', content=?, meta=?, is_active=1, is_global=1, updated_at=? WHERE id=?",
                ("Automatic VRAM Arbitrator", filter_code, meta, ts, fid),
            )
        else:
            cur.execute(
                "INSERT INTO function (id, user_id, name, type, content, meta, valves, is_active, is_global, updated_at, created_at) "
                "VALUES (?, ?, ?, 'filter', ?, ?, '{}', 1, 1, ?, ?)",
                (fid, admin_id, "Automatic VRAM Arbitrator", filter_code, meta, ts, ts),
            )
        conn.commit()
        return True
    finally:
        conn.close()


def _deactivate_vram_arbitrator_filter(db_path: str = "/app/backend/data/webui.db") -> None:
    """Deactivate vram_arbitrator filter when neither heavy-llm nor media is enabled."""
    p = Path(db_path)
    if not p.is_file():
        return
    conn = sqlite3.connect(str(p), timeout=30.0)
    try:
        cur = conn.cursor()
        cur.execute(
            "UPDATE function SET is_active=0, is_global=0, updated_at=? WHERE id='vram_arbitrator' AND (is_active=1 OR is_global=1)",
            (int(time.time()),),
        )
        conn.commit()
    finally:
        conn.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Sync Open WebUI configuration.")
    parser.add_argument(
        "--reset-managed",
        action="store_true",
        help="Restore all stack-managed defaults, overriding user edits.",
    )
    args = parser.parse_args(argv)
    asyncio.run(sync(reset_managed=args.reset_managed))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
