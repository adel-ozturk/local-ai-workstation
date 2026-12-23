"""Idempotent configuration sync for Open WebUI v0.14.0 SQLite config store.

Keeps the four dedicated ComfyUI image connections (Z-Image-Turbo default, Chroma1-HD,
NewBie-Image Exp0.1, Qwen-Image-Edit), Video (Wan 2.2 TI2V-5B), local llama-server
router mode (Qwen4-35B-A3B on :8085), BM25 tool search, admin-only MCP and Jupyter
sandbox settings, fast DE/EN/TR voice (Faster-Whisper base + local Piper ONNX),
SearXNG, and Docling Markdown-RAG aligned while preserving user accounts and chats.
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

    # 1. Dedicated image connections (strict capability separation avoids generator/edit UNet collisions)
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

    newbie_conn = normalize_image_connection({
        "id": "comfyui-newbie",
        "name": "ComfyUI NewBie-Image Exp0.1 (Illustration, 20 Steps)",
        "type": "comfyui",
        "url": "http://host.docker.internal:8188",
        "key": "",
        "config": {
            "enable": True,
            "auth_type": "none",
            "capabilities": {"image_generation": True, "image_edit": False},
            "model_ids": ["NewBie-Image-Exp0.1-bf16.safetensors"],
            "access_grants": PUBLIC_ACCESS_GRANTS,
            "size": "1024x1024",
            "steps": 20,
            "workflow": _load_wf("openwebui_newbie_image_api.json"),
            "nodes": [
                {"type": "prompt", "key": "text", "node_ids": ["4"]},
                {"type": "negative_prompt", "key": "text", "node_ids": ["5"]},
                {"type": "width", "key": "width", "node_ids": ["6"]},
                {"type": "height", "key": "height", "node_ids": ["6"]},
                {"type": "n", "key": "batch_size", "node_ids": ["6"]},
                {"type": "steps", "key": "steps", "node_ids": ["7"]},
                {"type": "seed", "key": "seed", "node_ids": ["7"]},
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

    # 2. ComfyUI Video Connection (Wan 2.2 TI2V-5B Q6_K, 832x480 @ 24fps, 16 steps)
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

    # 3. Native MCP Streamable-HTTP Tool Server (admin-only RBAC: access_grants=[] protects /workspace)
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
            "description": "Hardened local MCP server for /workspace (admin-only), datetime, web text, and math",
        },
    }

    # 4. Least-privilege user permissions: regular users get chat/web/image/video,
    #    while Jupyter code execution on /workspace stays admin-only
    perms = await Config.get("user.permissions") or {}
    features = dict(perms.get("features") or {})
    features["video_generation"] = True
    features["image_generation"] = True
    features["web_search"] = True
    features["code_interpreter"] = False
    perms["features"] = features

    # Preserve admin-chosen default TTS voice across restarts
    existing_tts_voice = await Config.get("audio.tts.voice")
    tts_voice = existing_tts_voice if existing_tts_voice else "auto"

    updates = {
        # Security & Privacy
        "ui.enable_signup": False,
        "ui.default_user_role": "pending",
        "ui.enable_community_sharing": False,
        "auth.admin.show": False,
        # Local llama-server router mode (port 8085, WSL2-only, 0 MiB idle VRAM, no cloud traffic)
        "openai.enable": True,
        "openai.api_base_urls": ["http://host.docker.internal:8085/v1"],
        "openai.api_keys": ["local-llama-key"],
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
        # Ollama & background task tuning (no serial queue stalls on NUM_PARALLEL=1)
        "ollama.enable": True,
        "ollama.base_urls": ["http://host.docker.internal:11434"],
        "system_model.default": "",
        "system_model.follow_up.enable": False,
        "system_model.title.enable": False,
        "system_model.tags.enable": False,
        "system_model.query.retrieval.enable": True,
        "system_model.query.search.enable": True,
        "system_model.voice.prompt.enable": False,
        # Hybrid RAG + Docling Markdown structure + reranker + YouTube DE/EN/TR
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
        # Private local web search (SearXNG)
        "web.search.enable": True,
        "web.search.engine": "searxng",
        "web.search.searxng_query_url": "http://searxng:8080/search?q=<query>&format=json",
        "web.search.result_count": 5,
        # Voice (DE/EN/TR CPU pipeline, 0 MiB VRAM)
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
        # Air-gapped Jupyter code execution & interpreter (admin-only via user.permissions)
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
        # BM25 tool search: keeps unused built-in tool schemas out of every prompt
        "chat.tool_search.enable": True,
        "chat.tool_search.engine": "bm25",
        "chat.tool_search.defer_builtin_tools": True,
        "chat.tool_search.always_loaded": [
            "generate_image",
            "search_web",
            "fetch_url",
            "calculate_math",
            "get_current_datetime",
        ],
        # Image generation & editing (ComfyUI; prompt.enable=False avoids an extra Ollama swap before render)
        "image_generation.enable": True,
        "image_generation.prompt.enable": False,
        "images.edit.enable": True,
        "images.connections": [zimage_conn, chroma_conn, newbie_conn, qwen_edit_conn],
        "image_generation.default_model": "comfyui-zimage:z_image_turbo_bf16.safetensors",
        "images.edit.default_model": "comfyui-qwen-edit:Qwen_Image_Edit-Q4_K_M.gguf",
        # Video generation (ComfyUI Wan 2.2 TI2V-5B)
        "video_generation.enable": True,
        "videos.connections": [video_conn],
        "video_generation.default_model": "comfyui-video:Wan2.2-TI2V-5B-Q6_K.gguf",
        "user.permissions": perms,
    }

    await Config.upsert(updates)
    _sync_model_preset(
        model_id="gemma4-voice:e4b",
        param_updates={"think": False, "num_predict": 180, "keep_alive": "30m"},
        default_description="Fast live-voice model (DE/EN/TR, thinking off, no tool schemas)",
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
    _sync_model_preset(
        model_id="qwen4-35b-a3b",
        param_updates={"temperature": 0.6, "top_p": 0.95, "top_k": 20},
        default_description="Qwen4-35B-A3B UD-IQ4_XS (llama-server router mode, MTP + NVMe Engram, hybrid MoE)",
        grant_public=True,
        meta_updates={
            "capabilities": {
                "vision": True,
                "file_upload": True,
                "web_search": True,
                "image_generation": True,
                "code_interpreter": True,
                "builtin_tools": True,
                "usage": True,
            }
        },
    )
    _sync_vram_arbitrator_filter()
    print(
        f"[OK] Synced {len(updates)} Open WebUI config keys + "
        "4 ComfyUI image connections + gemma4-voice:e4b + qwen4-35b-a3b (llama-server :8085) + vram_arbitrator filter"
    )


def _sync_model_preset(
    model_id: str,
    param_updates: dict,
    default_description: str,
    grant_public: bool = False,
    meta_updates: dict | None = None,
    db_path: str = "/app/backend/data/webui.db",
) -> None:
    """Idempotently upsert a model preset in Open WebUI's SQLite DB without overwriting unrelated UI edits."""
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
        ts = int(time.time())

        existing = cur.execute("SELECT params, meta FROM model WHERE id=?", (model_id,)).fetchone()
        params = json.loads(existing[0]) if (existing and existing[0]) else {}
        params.update(param_updates)
        meta = json.loads(existing[1]) if (existing and existing[1]) else {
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

        if grant_public:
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


VRAM_ARBITRATOR_CODE = '''"""
title: Automatic VRAM Arbitrator (Ollama <-> llama-server)
description: Automatically evicts conflicting LLM backends from the RTX 4070 SUPER before switching between Ollama and llama-server (Qwen4-35B-A3B).
version: 1.0.0
"""
import asyncio
import json
import time
import urllib.error
import urllib.request
from typing import Optional
from pydantic import BaseModel, Field


class Filter:
    class Valves(BaseModel):
        priority: int = Field(default=0, description="Filter priority (0 runs first)")
        ollama_url: str = Field(default="http://host.docker.internal:11434", description="Ollama base URL")
        llama_server_url: str = Field(default="http://host.docker.internal:8085", description="llama-server Router URL")
        llama_server_api_key: str = Field(default="local-llama-key", description="llama-server bearer API key")
        preserve_embedding_models: bool = Field(
            default=True,
            description="Keep tiny embedding models (e.g. bge-m3) in VRAM when switching to llama-server (~827 MiB headroom fits bge-m3)",
        )

    def __init__(self):
        self.valves = self.Valves()
        self._opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def _http_json(self, url: str, payload: Optional[dict] = None, timeout: float = 3.0, bearer: Optional[str] = None):
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        headers = {"Content-Type": "application/json"} if data is not None else {}
        if bearer:
            headers["Authorization"] = f"Bearer {bearer}"
        req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data is not None else "GET")
        try:
            with self._opener.open(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                return resp.status, (json.loads(raw) if raw.strip() else {})
        except urllib.error.HTTPError as e:
            return e.code, {}
        except Exception:
            return 0, {}

    def _arbitrate_sync(self, model_id: str) -> None:
        if not model_id:
            return
        llama_url = self.valves.llama_server_url.rstrip("/")
        ollama_url = self.valves.ollama_url.rstrip("/")
        key = self.valves.llama_server_api_key

        st, mdata = self._http_json(f"{llama_url}/models", timeout=1.5, bearer=key)
        entries = mdata.get("data", []) if (st == 200 and isinstance(mdata, dict)) else []
        llama_ids = {e.get("id") for e in entries if e.get("id")}
        loaded_llama = [
            e.get("id") for e in entries
            if e.get("id") and (
                (e.get("status") or {}).get("value") if isinstance(e.get("status"), dict) else e.get("status")
            ) in ("loaded", "loading")
        ]

        if model_id in llama_ids:
            # Switching TO llama-server (Qwen4): evict any heavy Ollama LLMs first
            ost, ps = self._http_json(f"{ollama_url}/api/ps", timeout=1.5)
            if ost != 200:
                return
            to_evict = []
            for m in (ps.get("models") or []):
                name = m.get("model") or m.get("name") or ""
                if not name:
                    continue
                if self.valves.preserve_embedding_models and any(k in name.lower() for k in ("bge", "embed", "nomic")):
                    continue
                code, _ = self._http_json(f"{ollama_url}/api/generate", {"model": name, "keep_alive": 0}, timeout=8.0)
                if code != 200:
                    self._http_json(f"{ollama_url}/api/embed", {"model": name, "input": "", "keep_alive": 0}, timeout=8.0)
                to_evict.append(name)
            if to_evict:
                for _ in range(20):
                    cst, check = self._http_json(f"{ollama_url}/api/ps", timeout=1.5)
                    if cst == 200:
                        rem = {(x.get("model") or x.get("name") or "") for x in (check.get("models") or [])}
                        if not any(n in rem for n in to_evict):
                            break
                    time.sleep(0.15)
        else:
            # Switching TO Ollama: unload any resident llama-server model first
            if not loaded_llama:
                return
            for mid in loaded_llama:
                code, _ = self._http_json(f"{llama_url}/models/unload", {"model": mid}, timeout=8.0, bearer=key)
                if code != 200:
                    self._http_json(f"{llama_url}/models/unload", {"model_name": mid}, timeout=8.0, bearer=key)
            for _ in range(25):
                cst, check = self._http_json(f"{llama_url}/models", timeout=1.5, bearer=key)
                if cst == 200 and isinstance(check, dict):
                    still = [
                        e.get("id") for e in (check.get("data") or [])
                        if ((e.get("status") or {}).get("value") if isinstance(e.get("status"), dict) else e.get("status")) in ("loaded", "loading")
                    ]
                    if not still:
                        break
                time.sleep(0.15)

    async def inlet(self, body: dict, __user__: Optional[dict] = None) -> dict:
        try:
            model_id = str(body.get("model") or "").strip()
            await asyncio.to_thread(self._arbitrate_sync, model_id)
        except Exception:
            pass
        return body
'''


def _sync_vram_arbitrator_filter(db_path: str = "/app/backend/data/webui.db") -> None:
    """Idempotently installs/updates the global VRAM Arbitrator Filter (Ollama <-> llama-server)."""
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
        ts = int(time.time())
        fid = "vram_arbitrator"
        meta = json.dumps({
            "description": "Automatischer VRAM-Arbitrator zwischen Ollama und llama-server (Qwen4-35B-A3B)",
            "manifest": {
                "title": "Automatic VRAM Arbitrator (Ollama <-> llama-server)",
                "version": "1.0.0",
            },
        }, separators=(",", ":"))
        existing = cur.execute("SELECT id FROM function WHERE id=?", (fid,)).fetchone()
        if existing:
            cur.execute(
                "UPDATE function SET name=?, type='filter', content=?, meta=?, is_active=1, is_global=1, updated_at=? WHERE id=?",
                ("Automatic VRAM Arbitrator", VRAM_ARBITRATOR_CODE, meta, ts, fid),
            )
        else:
            cur.execute(
                "INSERT INTO function (id, user_id, name, type, content, meta, valves, is_active, is_global, updated_at, created_at) "
                "VALUES (?, ?, ?, 'filter', ?, ?, '{}', 1, 1, ?, ?)",
                (fid, admin_id, "Automatic VRAM Arbitrator", VRAM_ARBITRATOR_CODE, meta, ts, ts),
            )
        conn.commit()
    finally:
        conn.close()


if __name__ == "__main__":
    asyncio.run(sync())
