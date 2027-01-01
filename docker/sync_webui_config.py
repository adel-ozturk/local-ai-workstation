"""Idempotent configuration sync for Open WebUI v0.14.0 SQLite config store.

Keeps ComfyUI image/video connections, MCP tool server (admin-only), air-gapped
Jupyter code execution (admin-only), CPU voice routing, SearXNG, Docling RAG,
model presets, and the global vram_arbitrator filter in sync while preserving
user accounts, chats, and extra UI-added MCP servers.
"""

import asyncio
import json
import os
import re
import sqlite3
import sys
import time
import uuid
from pathlib import Path

if "/app/backend" not in sys.path:
    sys.path.insert(0, "/app/backend")

from open_webui.models.config import Config
from open_webui.utils.images.connections import PUBLIC_ACCESS_GRANTS, normalize_image_connection
from open_webui.utils.videos.connections import normalize_video_connection

WORKFLOWS_DIR = Path("/app/workflows")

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


async def sync() -> None:
    modules = _enabled_modules()
    rag_enabled = "rag" in modules
    search_enabled = "search" in modules
    heavy_llm_enabled = "heavy-llm" in modules
    voice_enabled = "voice" in modules
    media_enabled = "media" in modules
    sandbox_enabled = "sandbox" in modules

    jupyter_token = (
        _require_env("CODE_EXECUTION_JUPYTER_AUTH_TOKEN", "sourced from JUPYTER_TOKEN")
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
    voice_model_id = os.environ.get("VOICE_MODEL_ID", "gemma4-voice:e4b").strip()
    heavy_llm_presets = _parse_csv_env("HEAVY_LLM_PRESETS", DEFAULT_HEAVY_LLM_PRESETS)

    # 1. Dedicated image connections (only for enabled ComfyUI pipelines).
    img_conns: list[dict] = []
    default_img_model = ""
    default_edit_model = ""
    has_img_gen = False
    has_img_edit = False

    if "z-image" in pipelines:
        img_conns.append(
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
        img_conns.append(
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
        img_conns.append(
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
        img_conns.append(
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

    # 2. ComfyUI video connection (Wan 2.2 T2V-A14B MoE Q4_K_M + LightX2V 6-step + MMAudio 44k v2).
    vid_conns: list[dict] = []
    default_vid_model = ""
    if "wan-video" in pipelines:
        vid_conns.append(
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

    # 3. Split Streamable-HTTP MCP tool servers (admin-only: access_grants=[]).
    # Migrate legacy local-mcp-tools while preserving user-added MCP connections.
    managed_mcp_ids = {"local-mcp-tools", "local-mcp-web", "local-mcp-workspace"}
    existing_tools = await Config.get("tool_server.connections", []) or []
    other_tools = [
        t for t in existing_tools
        if (t.get("info") or {}).get("id") not in managed_mcp_ids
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

    # 4. User permissions: regular users get enabled chat/web/image/video; code interpreter stays admin-only.
    perms = await Config.get("user.permissions") or {}
    features = dict(perms.get("features") or {})
    features["video_generation"] = bool(vid_conns)
    features["image_generation"] = bool(has_img_gen)
    features["web_search"] = search_enabled
    features["code_interpreter"] = False
    perms["features"] = features

    # Preserve admin-chosen default TTS voice across restarts; map single non-DE/EN/TR language directly.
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
    if has_img_gen:
        always_loaded.append("generate_image")
    if vid_conns:
        always_loaded.append("generate_video")
    if search_enabled:
        always_loaded.append("search_web")
    if sandbox_enabled:
        always_loaded.extend(["fetch_webpage_text", "calculate_math", "get_current_datetime"])

    updates: dict = {
        # Auth and privacy
        "ui.enable_signup": False,
        "ui.default_user_role": "pending",
        "ui.enable_community_sharing": False,
        "auth.admin.show": False,
        # Local llama-server router (port 8085, WSL2-only, 0 MiB idle VRAM)
        "openai.enable": heavy_llm_enabled,
        # Ollama and background task tuning (avoids queuing behind NUM_PARALLEL=1)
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
        # Air-gapped Jupyter code execution (admin-only via user.permissions)
        "code_execution.enable": sandbox_enabled,
        "code_interpreter.enable": sandbox_enabled,
        # MCP tool servers (admin-only via access_grants=[]) and built-in tool approvals
        "tool_server.connections": tool_connections,
        "chat.tool_permissions.enable": True,
        "chat.tool_permissions.auto.enable": True,
        # BM25 tool search: keep enabled core/MCP tools loaded instead of built-in fetch_url
        "chat.tool_search.enable": True,
        "chat.tool_search.engine": "bm25",
        "chat.tool_search.defer_builtin_tools": True,
        "chat.tool_search.always_loaded": always_loaded,
        # Image generation and editing
        "image_generation.enable": has_img_gen,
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

    if heavy_llm_enabled:
        updates.update({
            "openai.api_base_urls": ["http://host.docker.internal:8085/v1"],
            "openai.api_keys": [llama_api_key],
            "openai.api_configs": {
                "0": {
                    "enable": True,
                    "tags": [{"name": "llama-server"}],
                    "prefix_id": "",
                    "model_ids": [],
                    "connection_type": "local",
                    "auth_type": "bearer",
                }
            },
        })

    if rag_enabled:
        updates.update({
            "rag.content_extraction_engine": "docling",
            "rag.docling_server_url": "http://docling:5001",
            "rag.embedding_engine": "ollama",
            "rag.embedding_model": rag_embedding_model,
            "rag.embedding_batch_size": 16,
            "rag.enable_hybrid_search": True,
            "rag.enable_hybrid_search_enriched_texts": True,
            "rag.reranking_model": "BAAI/bge-reranker-v2-m3",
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
        updates.update({
            "rag.content_extraction_engine": "",
            "rag.embedding_engine": "",
            "rag.embedding_model": "",
            "rag.enable_hybrid_search": False,
            "rag.reranking_model": "",
        })

    if search_enabled:
        updates.update({
            "web.search.engine": "searxng",
            "web.search.searxng_query_url": "http://searxng:8080/search?q=<query>&format=json",
            "web.search.result_count": 5,
        })

    if voice_enabled:
        updates.update({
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
        updates.update({
            "audio.stt.engine": "",
            "audio.tts.engine": "",
        })

    if sandbox_enabled:
        updates.update({
            "code_execution.engine": "jupyter",
            "code_execution.jupyter.url": "http://jupyter:8888",
            "code_execution.jupyter.auth": "token",
            "code_execution.jupyter.auth_token": jupyter_token,
            "code_execution.jupyter.timeout": 120,
            "code_interpreter.engine": "jupyter",
            "code_interpreter.jupyter.url": "http://jupyter:8888",
            "code_interpreter.jupyter.auth": "token",
            "code_interpreter.jupyter.auth_token": jupyter_token,
            "code_interpreter.jupyter.timeout": 120,
        })

    await Config.upsert(updates)

    qwen4_meta = {
        "capabilities": {
            "vision": True,
            "file_upload": True,
            "web_search": search_enabled,
            "image_generation": has_img_gen,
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
                )
            )
        sqlite_results.append(_sync_vram_arbitrator_filter())
    else:
        _deactivate_vram_arbitrator_filter()

    if all(sqlite_results):
        print(
            f"[OK] Synced {len(updates)} Open WebUI config keys "
            f"(modules={','.join(sorted(modules))}, image_conns={len(img_conns)}, video_conns={len(vid_conns)})"
        )
    else:
        print(
            f"[OK] Synced {len(updates)} Open WebUI config keys "
            "(SQLite model presets and vram_arbitrator filter deferred until first admin account is created)"
        )


def _sync_model_preset(
    model_id: str,
    param_updates: dict,
    default_description: str,
    grant_public: bool = False,
    meta_updates: dict | None = None,
    db_path: str = "/app/backend/data/webui.db",
) -> bool:
    """Idempotently upsert a model preset in Open WebUI's SQLite DB."""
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
        params = dict(existing_params)
        params.update(param_updates)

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
        meta = dict(existing_meta)
        if meta_updates:
            for mk, mv in meta_updates.items():
                if isinstance(mv, dict) and isinstance(meta.get(mk), dict):
                    merged = dict(meta[mk])
                    merged.update(mv)
                    meta[mk] = merged
                else:
                    meta[mk] = mv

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

        if grant_public:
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
                "description": "Automatic VRAM arbitrator between Ollama and llama-server",
                "manifest": {
                    "title": "Automatic VRAM Arbitrator (Ollama <-> llama-server)",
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
    """Deactivate vram_arbitrator filter when heavy-llm is disabled."""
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


if __name__ == "__main__":
    asyncio.run(sync())
