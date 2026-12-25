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
    jupyter_token = _require_env("CODE_EXECUTION_JUPYTER_AUTH_TOKEN", "sourced from JUPYTER_TOKEN")
    llama_api_key = _require_env("OPENAI_API_KEY", "sourced from LLAMA_SERVER_API_KEY")

    # 1. Dedicated image connections (separate generator and edit UNets).
    zimage_conn = normalize_image_connection({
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

    chroma_conn = normalize_image_connection({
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

    qwen_edit_conn = normalize_image_connection({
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

    # 2. ComfyUI video connection (Wan 2.2 T2V-A14B MoE Q4_K_M + LightX2V 6-step + MMAudio 44k v2).
    video_14b_conn = normalize_video_connection({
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

    # 3. Streamable-HTTP MCP tool server (admin-only: access_grants=[] protects /workspace).
    existing_tools = await Config.get("tool_server.connections", []) or []
    other_tools = [
        t for t in existing_tools
        if (t.get("info") or {}).get("id") != "local-mcp-tools"
    ]
    local_mcp = {
        "url": "http://mcp-tools:8002/mcp",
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
            "id": "local-mcp-tools",
            "name": "Local MCP Tools (Workspace, Web, Time, Math)",
            "description": "Local MCP server for /workspace (admin-only), datetime, web fetch, and math",
        },
    }

    # 4. User permissions: regular users get chat/web/image/video; code interpreter stays admin-only.
    perms = await Config.get("user.permissions") or {}
    features = dict(perms.get("features") or {})
    features["video_generation"] = True
    features["image_generation"] = True
    features["web_search"] = True
    features["code_interpreter"] = False
    perms["features"] = features

    # Preserve admin-chosen default TTS voice across restarts.
    existing_tts_voice = await Config.get("audio.tts.voice")
    tts_voice = existing_tts_voice if existing_tts_voice else "auto"

    updates = {
        # Auth and privacy
        "ui.enable_signup": False,
        "ui.default_user_role": "pending",
        "ui.enable_community_sharing": False,
        "auth.admin.show": False,
        # Local llama-server router (port 8085, WSL2-only, 0 MiB idle VRAM)
        "openai.enable": True,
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
        # Ollama and background task tuning (avoids queuing behind NUM_PARALLEL=1)
        "ollama.enable": True,
        "ollama.base_urls": ["http://host.docker.internal:11434"],
        "system_model.default": "",
        "system_model.follow_up.enable": False,
        "system_model.title.enable": False,
        "system_model.tags.enable": False,
        "system_model.query.retrieval.enable": True,
        "system_model.query.search.enable": True,
        "system_model.voice.prompt.enable": False,
        # Hybrid RAG + Docling Markdown extraction + YouTube transcript languages
        "rag.content_extraction_engine": "docling",
        "rag.docling_server_url": "http://docling:5001",
        "rag.embedding_engine": "ollama",
        "rag.embedding_model": "bge-m3:latest",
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
        "rag.youtube_loader_language": ["de", "en", "tr"],
        # Local web metasearch (SearXNG) and web loader guardrails
        "web.search.enable": True,
        "web.search.engine": "searxng",
        "web.search.searxng_query_url": "http://searxng:8080/search?q=<query>&format=json",
        "web.search.result_count": 5,
        "web.search.trust_env": False,
        "web.loader.ssl_verification": True,
        # CPU-only voice pipeline (DE/EN/TR, 0 MiB VRAM)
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
        # Air-gapped Jupyter code execution (admin-only via user.permissions)
        "code_execution.enable": True,
        "code_execution.engine": "jupyter",
        "code_execution.jupyter.url": "http://jupyter:8888",
        "code_execution.jupyter.auth": "token",
        "code_execution.jupyter.auth_token": jupyter_token,
        "code_execution.jupyter.timeout": 120,
        "code_interpreter.enable": True,
        "code_interpreter.engine": "jupyter",
        "code_interpreter.jupyter.url": "http://jupyter:8888",
        "code_interpreter.jupyter.auth": "token",
        "code_interpreter.jupyter.auth_token": jupyter_token,
        "code_interpreter.jupyter.timeout": 120,
        # MCP tool server (admin-only via access_grants=[])
        "tool_server.connections": [local_mcp] + other_tools,
        # BM25 tool search: keep DNS-pinned MCP fetch_webpage_text loaded instead of built-in fetch_url
        "chat.tool_search.enable": True,
        "chat.tool_search.engine": "bm25",
        "chat.tool_search.defer_builtin_tools": True,
        "chat.tool_search.always_loaded": [
            "generate_image",
            "generate_video",
            "search_web",
            "fetch_webpage_text",
            "calculate_math",
            "get_current_datetime",
        ],
        # Image generation and editing (prompt rewrite off to avoid extra Ollama swap before render)
        "image_generation.enable": True,
        "image_generation.prompt.enable": False,
        "images.edit.enable": True,
        "images.connections": [zimage_conn, chroma_conn, qwen_edit_conn],
        "image_generation.default_model": "comfyui-zimage:z_image_turbo_bf16.safetensors",
        "images.edit.default_model": "comfyui-qwen-edit:Qwen_Image_Edit-Q4_K_M.gguf",
        # Video generation (Wan 2.2 T2V-A14B MoE 960x544 5s + MMAudio 44k v2)
        "video_generation.enable": True,
        "videos.connections": [video_14b_conn],
        "video_generation.default_model": "comfyui-video-14b:Wan2.2-T2V-A14B-Q4_K_M",
        "user.permissions": perms,
    }

    await Config.upsert(updates)

    qwen4_meta = {
        "capabilities": {
            "vision": True,
            "file_upload": True,
            "web_search": True,
            "image_generation": True,
            "code_interpreter": True,
            "builtin_tools": True,
            "usage": True,
        }
    }
    voice_ok = _sync_model_preset(
        model_id="gemma4-voice:e4b",
        param_updates={"think": False, "num_predict": 180, "keep_alive": "30m"},
        default_description="Fast live voice model (DE/EN/TR, think=false, tools disabled)",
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
    qwen16_ok = _sync_model_preset(
        model_id="qwen4-35b-a3b",
        param_updates={"temperature": 0.6, "top_p": 0.95, "top_k": 20},
        default_description="Qwen4-35B-A3B UD-IQ4_XS (llama-server router, 16k, MTP + NVMe Engram)",
        grant_public=True,
        meta_updates=qwen4_meta,
    )
    qwen32_ok = _sync_model_preset(
        model_id="qwen4-35b-a3b-32k",
        param_updates={"temperature": 0.6, "top_p": 0.95, "top_k": 20},
        default_description="Qwen4-35B-A3B UD-IQ4_XS (llama-server router, 32k, MTP + NVMe Engram)",
        grant_public=True,
        meta_updates=qwen4_meta,
    )
    filter_ok = _sync_vram_arbitrator_filter()

    if voice_ok and qwen16_ok and qwen32_ok and filter_ok:
        print(
            f"[OK] Synced {len(updates)} Open WebUI config keys + "
            "3 ComfyUI image connections + Wan 2.2 14B MoE + MMAudio + "
            "model presets (gemma4-voice:e4b, qwen4-35b-a3b, qwen4-35b-a3b-32k) + vram_arbitrator filter"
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


if __name__ == "__main__":
    asyncio.run(sync())
