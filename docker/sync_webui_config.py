"""Idempotent configuration sync for Open WebUI v0.14.0 SQLite config store.

Ensures Image (Chroma1-HD + Qwen-Image-Edit), Video (Wan 2.2 TI2V-5B),
MCP Tool Server (local-mcp-tools, Admin-only RBAC), Air-Gapped Jupyter Code Execution (Admin-only RBAC),
Voice (DE+EN female), SearXNG, Docling Markdown-RAG, and YouTube (de,en) stay synchronized
while preserving user accounts, chats, and any extra UI-added MCP servers.
"""
import asyncio
import json
import os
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
    return json.dumps(json.loads((WORKFLOWS_DIR / filename).read_text(encoding="utf-8")), separators=(",", ":"))


async def sync():
    jupyter_token = os.environ.get("CODE_EXECUTION_JUPYTER_AUTH_TOKEN", "")

    # 1. Unified Image Connection (Chroma1-HD Text-to-Image + Qwen-Image-Edit 4-Step)
    image_conn = normalize_image_connection({
        "id": "comfyui-images",
        "name": "ComfyUI (Chroma1-HD + Qwen-Image-Edit)",
        "type": "comfyui",
        "url": "http://host.docker.internal:8188",
        "key": "",
        "config": {
            "enable": True,
            "auth_type": "none",
            "capabilities": {"image_generation": True, "image_edit": True},
            "model_ids": ["Chroma1-HD-Q4_K_M.gguf", "Qwen_Image_Edit-Q4_K_M.gguf"],
            "access_grants": PUBLIC_ACCESS_GRANTS,
            "size": "1024x1024",
            "edit_size": "1024x1024",
            "steps": 24,
            "workflow": _load_wf("openwebui_chroma1_hd_api.json"),
            "nodes": [
                {"type": "prompt", "key": "text", "node_ids": ["5"]},
                {"type": "negative_prompt", "key": "text", "node_ids": ["6"]},
                {"type": "model", "key": "unet_name", "node_ids": ["1"]},
                {"type": "width", "key": "width", "node_ids": ["7"]},
                {"type": "height", "key": "height", "node_ids": ["7"]},
                {"type": "n", "key": "batch_size", "node_ids": ["7"]},
                {"type": "steps", "key": "steps", "node_ids": ["8"]},
                {"type": "seed", "key": "seed", "node_ids": ["8"]},
            ],
            "edit_workflow": _load_wf("openwebui_qwen_image_edit_api.json"),
            "edit_nodes": [
                {"type": "image", "key": "image", "node_ids": ["6"]},
                {"type": "prompt", "key": "prompt", "node_ids": ["8"]},
                {"type": "model", "key": "unet_name", "node_ids": ["1"]},
                {"type": "seed", "key": "seed", "node_ids": ["11"]},
            ],
        },
    })

    # 2. ComfyUI Video Connection (Wan 2.2 TI2V-5B Q6_K, 832x480 @ 24fps)
    video_conn = normalize_video_connection({
        "id": "comfyui-video",
        "name": "ComfyUI Video (Wan 2.2 TI2V-5B)",
        "type": "comfyui",
        "url": "http://host.docker.internal:8188",
        "key": "",
        "config": {
            "enable": True,
            "auth_type": "none",
            "model_ids": ["Wan2.2-TI2V-5B-Q6_K.gguf"],
            "access_grants": PUBLIC_ACCESS_GRANTS,
            "size": "832x480",
            "seconds": 2,
            "fps": 24.0,
            "workflow": _load_wf("openwebui_wan22_video_api.json"),
            "nodes": [
                {"type": "prompt", "key": "text", "node_ids": ["4"]},
                {"type": "negative_prompt", "key": "text", "node_ids": ["5"]},
                {"type": "model", "key": "unet_name", "node_ids": ["1"]},
                {"type": "seed", "key": "seed", "node_ids": ["8"]},
                {"type": "fps", "key": "fps", "node_ids": ["11"]},
            ],
        },
    })

    # 3. Native MCP Streamable-HTTP Tool Server (Admin-only RBAC: access_grants=[] protects D:\AI\workspace!)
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
            "name": "Local MCP Tools (Workspace, Web, Zeit, Mathe)",
            "description": "Gehaerter lokaler MCP-Server fuer D:\\AI\\workspace (Admin-only), Datum/Zeit, Web-Text und Mathe",
        },
    }

    # 4. Least-Privilege User Permissions: regular 'user' accounts get Chat/Web/Image/Video,
    #    while arbitrary Python Code-Interpreter access to D:\AI\workspace stays Admin-only!
    perms = await Config.get("user.permissions") or {}
    features = dict(perms.get("features") or {})
    features["video_generation"] = True
    features["image_generation"] = True
    features["web_search"] = True
    features["code_interpreter"] = False
    perms["features"] = features

    # Preserve admin-chosen default TTS voice in UI across restarts
    existing_tts_voice = await Config.get("audio.tts.voice")
    tts_voice = existing_tts_voice if existing_tts_voice else "auto"

    updates = {
        # Security & Privacy
        "ui.enable_signup": False,
        "ui.default_user_role": "pending",
        "ui.enable_community_sharing": False,
        "auth.admin.show": False,
        "openai.enable": False,
        # Ollama & Background Task Tuning (no serial Thinking blockades on NUM_PARALLEL=1, multi-turn RAG rewrite enabled)
        "ollama.enable": True,
        "ollama.base_urls": ["http://host.docker.internal:11434"],
        "system_model.default": "",
        "system_model.follow_up.enable": False,
        "system_model.title.enable": False,
        "system_model.tags.enable": False,
        "system_model.query.retrieval.enable": True,
        "system_model.query.search.enable": True,
        # Hybrid-RAG + Docling Markdown Structure + Broadened Reranker Funnel + YouTube DE/EN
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
        # Private Local Web Search (SearXNG)
        "web.search.enable": True,
        "web.search.engine": "searxng",
        "web.search.searxng_query_url": "http://searxng:8080/search?q=<query>&format=json",
        "web.search.result_count": 5,
        # Voice (DE+EN+TR Multi-Voice CPU, 0 MiB VRAM - weiblich & maennlich in UI waehlbar)
        "audio.stt.engine": "openai",
        "audio.stt.openai.api_base_url": "http://speaches:8000/v1",
        "audio.stt.openai.api_key": "local-key",
        "audio.stt.model": "Systran/faster-whisper-small",
        "audio.tts.engine": "openai",
        "audio.tts.openai.api_base_url": "http://tts-router:8001/v1",
        "audio.tts.openai.api_key": "local-key",
        "audio.tts.model": "auto-de-en-tr",
        "audio.tts.voice": tts_voice,
        "audio.tts.split_on": "punctuation",
        # Real Air-Gapped Jupyter Code Execution & Code Interpreter (Admin-only via user.permissions)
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
        # MCP Tool Server (Admin-only via access_grants=[])
        "tool_server.connections": [local_mcp] + other_tools,
        # Image Generation & Editing (ComfyUI; prompt.enable=False avoids redundant Ollama load/unload swap before render)
        "image_generation.enable": True,
        "image_generation.prompt.enable": False,
        "images.edit.enable": True,
        "images.connections": [image_conn],
        "image_generation.default_model": "comfyui-images:Chroma1-HD-Q4_K_M.gguf",
        "images.edit.default_model": "comfyui-images:Qwen_Image_Edit-Q4_K_M.gguf",
        # Video Generation (ComfyUI Wan 2.2 TI2V-5B)
        "video_generation.enable": True,
        "videos.connections": [video_conn],
        "video_generation.default_model": "comfyui-video:Wan2.2-TI2V-5B-Q6_K.gguf",
        "user.permissions": perms,
    }

    await Config.upsert(updates)
    _sync_voice_model_preset()
    print(f"[OK] Synced {len(updates)} hardened Open WebUI config keys + gemma4-voice:e4b (think=false)")


def _sync_voice_model_preset(db_path: str = "/app/backend/data/webui.db") -> None:
    """Ensure gemma4-voice:e4b defaults to think=false in Open WebUI with read access for all users."""
    p = Path(db_path)
    if not p.is_file():
        return
    conn = sqlite3.connect(str(p))
    try:
        cur = conn.cursor()
        admin_row = cur.execute("SELECT id FROM user WHERE role='admin' ORDER BY created_at ASC LIMIT 1").fetchone()
        if not admin_row:
            return
        admin_id = admin_row[0]
        model_id = "gemma4-voice:e4b"
        ts = int(time.time())

        existing = cur.execute("SELECT params, meta FROM model WHERE id=?", (model_id,)).fetchone()
        params = json.loads(existing[0]) if (existing and existing[0]) else {}
        params["think"] = False
        meta = json.loads(existing[1]) if (existing and existing[1]) else {
            "profile_image_url": None,
            "background_image_url": None,
            "description": "Ultraschnelles Live-Voice-Modell (DE/EN/TR, Thinking AUS, 8k Kontext)",
            "i18n": None,
            "capabilities": None,
            "knowledge": None,
            "subagents": None,
            "voice": None,
            "voice_avatar": None,
        }
        params_json = json.dumps(params, separators=(",", ":"))
        meta_json = json.dumps(meta, separators=(",", ":"))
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

        grant = cur.execute(
            "SELECT id FROM access_grant WHERE resource_type='model' AND resource_id=? AND principal_type='user' AND principal_id='*'",
            (model_id,),
        ).fetchone()
        if not grant:
            cur.execute(
                "INSERT INTO access_grant (id, resource_type, resource_id, principal_type, principal_id, permission, created_at) "
                "VALUES (?, 'model', ?, 'user', '*', 'read', ?)",
                (str(uuid.uuid4()), model_id, ts),
            )

        snap = json.dumps(
            {"name": model_id, "base_model_id": None, "params": params, "meta": meta},
            separators=(",", ":"),
        )
        cur.execute(
            "INSERT OR IGNORE INTO model_history (id, model_id, parent_id, snapshot, user_id, commit_message, created_at) "
            "VALUES (?, ?, NULL, ?, ?, NULL, ?)",
            (vid, model_id, snap, admin_id, ts),
        )
        conn.commit()
    finally:
        conn.close()


if __name__ == "__main__":
    asyncio.run(sync())
