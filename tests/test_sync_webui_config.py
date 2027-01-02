import asyncio
import json
import sqlite3
import sys
import types
from pathlib import Path

import pytest
from conftest import load_project_module, resolve_repo_path


def _init_webui_db(db_path: Path) -> None:
    conn = sqlite3.connect(str(db_path))
    try:
        conn.executescript(
            """
            CREATE TABLE user (
                id TEXT PRIMARY KEY,
                role TEXT,
                created_at INTEGER
            );
            CREATE TABLE model (
                id TEXT PRIMARY KEY,
                user_id TEXT,
                base_model_id TEXT,
                name TEXT,
                params TEXT,
                meta TEXT,
                updated_at INTEGER,
                created_at INTEGER,
                is_active INTEGER,
                version_id TEXT
            );
            CREATE TABLE access_grant (
                id TEXT PRIMARY KEY,
                resource_type TEXT,
                resource_id TEXT,
                principal_type TEXT,
                principal_id TEXT,
                permission TEXT,
                created_at INTEGER
            );
            CREATE TABLE model_history (
                id TEXT PRIMARY KEY,
                model_id TEXT,
                parent_id TEXT,
                snapshot TEXT,
                user_id TEXT,
                commit_message TEXT,
                created_at INTEGER
            );
            CREATE TABLE function (
                id TEXT PRIMARY KEY,
                user_id TEXT,
                name TEXT,
                type TEXT,
                content TEXT,
                meta TEXT,
                valves TEXT,
                is_active INTEGER,
                is_global INTEGER,
                updated_at INTEGER,
                created_at INTEGER
            );
            INSERT INTO user (id, role, created_at) VALUES ('admin-1', 'admin', 1000);
            """
        )
        conn.commit()
    finally:
        conn.close()


@pytest.fixture
def sync_env(monkeypatch: pytest.MonkeyPatch, tmp_path: Path):
    store: dict = {}
    upserts: list[dict] = []

    class FakeConfig:
        @staticmethod
        async def get(key, default=None):
            return store.get(key, default)

        @staticmethod
        async def upsert(updates: dict):
            upserts.append(updates)
            store.update(updates)

    open_webui_mod = types.ModuleType("open_webui")
    models_mod = types.ModuleType("open_webui.models")
    config_mod = types.ModuleType("open_webui.models.config")
    config_mod.Config = FakeConfig

    utils_mod = types.ModuleType("open_webui.utils")
    images_mod = types.ModuleType("open_webui.utils.images")
    img_conn_mod = types.ModuleType("open_webui.utils.images.connections")
    img_conn_mod.PUBLIC_ACCESS_GRANTS = [{"principal_type": "user", "principal_id": "*", "permission": "read"}]
    img_conn_mod.normalize_image_connection = lambda data: data

    videos_mod = types.ModuleType("open_webui.utils.videos")
    vid_conn_mod = types.ModuleType("open_webui.utils.videos.connections")
    vid_conn_mod.normalize_video_connection = lambda data: data

    for name, mod in {
        "open_webui": open_webui_mod,
        "open_webui.models": models_mod,
        "open_webui.models.config": config_mod,
        "open_webui.utils": utils_mod,
        "open_webui.utils.images": images_mod,
        "open_webui.utils.images.connections": img_conn_mod,
        "open_webui.utils.videos": videos_mod,
        "open_webui.utils.videos.connections": vid_conn_mod,
    }.items():
        monkeypatch.setitem(sys.modules, name, mod)

    mod = load_project_module("sync_webui_config_test", "docker/sync_webui_config.py")
    mod.SYNC_STATE_PATH = tmp_path / ".ai-stack-sync.json"
    db_path = tmp_path / "webui.db"
    _init_webui_db(db_path)
    return mod, store, upserts, db_path


def test_sync_model_preset_insert_and_idempotent_update(sync_env):
    mod, _, _, db_path = sync_env
    mod._sync_model_preset(
        model_id="gemma4-voice:e4b",
        param_updates={"think": False, "num_predict": 180},
        default_description="Voice model",
        grant_public=True,
        meta_updates={"capabilities": {"vision": True, "builtin_tools": False}},
        db_path=str(db_path),
    )

    conn = sqlite3.connect(str(db_path))
    row = conn.execute("SELECT params, meta, version_id FROM model WHERE id='gemma4-voice:e4b'").fetchone()
    params = json.loads(row[0])
    meta = json.loads(row[1])
    first_version_id = row[2]
    params["custom_key"] = "keep-me"
    meta["custom_meta"] = 42
    conn.execute(
        "UPDATE model SET params=?, meta=? WHERE id='gemma4-voice:e4b'",
        (json.dumps(params), json.dumps(meta)),
    )
    conn.commit()
    conn.close()

    # Re-run with identical params/meta: should NOT insert a duplicate model_history row.
    assert (
        mod._sync_model_preset(
            model_id="gemma4-voice:e4b",
            param_updates={"think": False, "num_predict": 180},
            default_description="Voice model",
            grant_public=True,
            meta_updates={"capabilities": {"vision": True, "builtin_tools": False}},
            db_path=str(db_path),
        )
        is True
    )
    conn = sqlite3.connect(str(db_path))
    assert conn.execute("SELECT COUNT(*) FROM model_history WHERE model_id='gemma4-voice:e4b'").fetchone()[0] == 1
    conn.close()

    # Re-run with an actual change: should update managed fields and chain parent_id in model_history.
    mod._sync_model_preset(
        model_id="gemma4-voice:e4b",
        param_updates={"think": False, "num_predict": 200},
        default_description="Voice model",
        grant_public=True,
        meta_updates={"capabilities": {"web_search": False}},
        db_path=str(db_path),
    )

    conn = sqlite3.connect(str(db_path))
    params_after, meta_after, second_version_id = conn.execute(
        "SELECT params, meta, version_id FROM model WHERE id='gemma4-voice:e4b'"
    ).fetchone()
    params_after = json.loads(params_after)
    meta_after = json.loads(meta_after)
    grant_count = conn.execute("SELECT COUNT(*) FROM access_grant WHERE resource_id='gemma4-voice:e4b'").fetchone()[0]
    history_rows = conn.execute(
        "SELECT id, parent_id FROM model_history WHERE model_id='gemma4-voice:e4b' ORDER BY created_at"
    ).fetchall()
    conn.close()

    assert params_after["num_predict"] == 200
    assert params_after["custom_key"] == "keep-me"
    assert meta_after["custom_meta"] == 42
    assert meta_after["capabilities"] == {"vision": True, "builtin_tools": False, "web_search": False}
    assert grant_count == 1
    assert len(history_rows) == 2
    assert history_rows[0] == (first_version_id, None)
    assert history_rows[1] == (second_version_id, first_version_id)


def test_sync_vram_arbitrator_filter_loads_file_and_upserts(sync_env):
    mod, _, _, db_path = sync_env
    assert mod._sync_vram_arbitrator_filter(db_path=str(db_path)) is True

    # Pin updated_at to a sentinel and re-run: unchanged filter must skip UPDATE.
    conn = sqlite3.connect(str(db_path))
    conn.execute("UPDATE function SET updated_at=12345 WHERE id='vram_arbitrator'")
    conn.commit()
    conn.close()

    assert mod._sync_vram_arbitrator_filter(db_path=str(db_path)) is True

    conn = sqlite3.connect(str(db_path))
    rows = conn.execute(
        "SELECT id, type, content, meta, is_active, is_global, updated_at FROM function WHERE id='vram_arbitrator'"
    ).fetchall()
    conn.close()

    assert len(rows) == 1
    fid, ftype, content, meta_raw, is_active, is_global, updated_at = rows[0]
    meta = json.loads(meta_raw)
    assert (fid, ftype, is_active, is_global, updated_at) == ("vram_arbitrator", "filter", 1, 1, 12345)
    assert meta["manifest"]["version"] == "1.3.0"
    assert "class Filter" in content
    assert "local-llama-key" not in content


def test_sync_fails_fast_without_required_secrets(sync_env, monkeypatch: pytest.MonkeyPatch):
    mod, _, _, _ = sync_env
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    monkeypatch.setenv("CODE_INTERPRETER_JUPYTER_AUTH_TOKEN", "valid-token")
    with pytest.raises(RuntimeError, match="OPENAI_API_KEY"):
        asyncio.run(mod.sync())

    monkeypatch.setenv("OPENAI_API_KEY", "valid-llama-key")
    monkeypatch.setenv("CODE_INTERPRETER_JUPYTER_AUTH_TOKEN", "REPLACE_WITH_RANDOM_HEX")
    with pytest.raises(RuntimeError, match="CODE_INTERPRETER_JUPYTER_AUTH_TOKEN"):
        asyncio.run(mod.sync())


def test_sync_reports_deferred_on_first_boot_without_admin(sync_env, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys):
    mod, _, _, _ = sync_env
    empty_db = tmp_path / "empty.db"
    _init_webui_db(empty_db)
    conn = sqlite3.connect(str(empty_db))
    conn.execute("DELETE FROM user")
    conn.commit()
    conn.close()

    monkeypatch.setenv("OPENAI_API_KEY", "unit-test-llama-key")
    monkeypatch.setenv("CODE_INTERPRETER_JUPYTER_AUTH_TOKEN", "unit-test-jupyter-token")
    mod.WORKFLOWS_DIR = resolve_repo_path("comfyui/workflows/openwebui_z_image_turbo_api.json").parent
    orig_preset = mod._sync_model_preset
    orig_filter = mod._sync_vram_arbitrator_filter
    monkeypatch.setattr(mod, "_sync_model_preset", lambda **kwargs: orig_preset(**{**kwargs, "db_path": str(empty_db)}))
    monkeypatch.setattr(mod, "_sync_vram_arbitrator_filter", lambda: orig_filter(db_path=str(empty_db)))

    asyncio.run(mod.sync())
    out = capsys.readouterr().out
    assert "deferred until first admin account is created" in out


def test_sync_enforces_rbac_preserves_mcp_and_loads_workflows(sync_env, monkeypatch: pytest.MonkeyPatch):
    mod, store, _, db_path = sync_env
    monkeypatch.setenv("OPENAI_API_KEY", "unit-test-llama-key")
    monkeypatch.setenv("CODE_INTERPRETER_JUPYTER_AUTH_TOKEN", "unit-test-jupyter-token")
    mod.WORKFLOWS_DIR = resolve_repo_path("comfyui/workflows/openwebui_z_image_turbo_api.json").parent

    extra_mcp = {"info": {"id": "custom-ui-mcp", "name": "Custom"}, "url": "http://example.local/mcp"}
    store["tool_server.connections"] = [
        {"info": {"id": "local-mcp-tools"}, "url": "http://old"},
        extra_mcp,
    ]
    store["user.permissions"] = {"features": {"code_interpreter": True, "notes": True}}

    orig_preset = mod._sync_model_preset
    orig_filter = mod._sync_vram_arbitrator_filter
    monkeypatch.setattr(
        mod,
        "_sync_model_preset",
        lambda **kwargs: orig_preset(**{**kwargs, "db_path": str(db_path)}),
    )
    monkeypatch.setattr(
        mod,
        "_sync_vram_arbitrator_filter",
        lambda: orig_filter(db_path=str(db_path)),
    )

    asyncio.run(mod.sync())

    assert store["user.permissions"]["features"]["code_interpreter"] is False
    assert store["user.permissions"]["features"]["notes"] is True
    assert store["openai.api_keys"] == ["unit-test-llama-key"]
    assert store["code_execution.engine"] == "pyodide"
    assert store["code_execution.jupyter.url"] == ""
    assert store["code_execution.jupyter.auth_token"] == ""
    assert store["code_interpreter.engine"] == "jupyter"
    assert store["code_interpreter.jupyter.auth_token"] == "unit-test-jupyter-token"
    assert store["audio.stt.model"] == "Systran/faster-whisper-base"
    assert store["web.loader.ssl_verification"] is True
    assert store["web.search.trust_env"] is False
    assert "fetch_webpage_text" in store["chat.tool_search.always_loaded"]
    assert "fetch_url" not in store["chat.tool_search.always_loaded"]

    conn = sqlite3.connect(str(db_path))
    synced_models = {row[0] for row in conn.execute("SELECT id FROM model").fetchall()}
    conn.close()
    assert {"gemma4-voice:e4b", "qwen4-35b-a3b", "qwen4-35b-a3b-32k"}.issubset(synced_models)

    tool_conns = store["tool_server.connections"]
    assert [t["info"]["id"] for t in tool_conns] == ["local-mcp-web", "local-mcp-workspace", "custom-ui-mcp"]
    assert tool_conns[0]["config"]["access_grants"] == []
    assert tool_conns[1]["config"]["access_grants"] == []
    assert store["chat.tool_permissions.enable"] is True
    assert store["chat.tool_permissions.auto.enable"] is True

    img_conns = store["images.connections"]
    assert [c["id"] for c in img_conns] == ["comfyui-zimage", "comfyui-chroma", "comfyui-qwen-edit"]
    vid_conns = store["videos.connections"]
    assert [c["id"] for c in vid_conns] == ["comfyui-video-14b"]

    # Contract check: every mapped node_id + input key exists in the corresponding workflow JSON,
    # and every internal [ref_node_id, slot] link resolves to a real node in that workflow.
    for conn_cfg in [*img_conns, *vid_conns]:
        cfg = conn_cfg["config"]
        wf_str = cfg.get("workflow") or cfg.get("edit_workflow")
        nodes = cfg.get("nodes") or cfg.get("edit_nodes") or []
        wf = json.loads(wf_str)
        assert isinstance(wf, dict) and wf
        assert nodes, f"{conn_cfg['id']}: missing nodes/edit_nodes"
        for entry in nodes:
            input_key = entry["key"]
            for nid in entry["node_ids"]:
                assert nid in wf, f"{conn_cfg['id']}: mapped node_id {nid!r} missing from workflow"
                assert input_key in (wf[nid].get("inputs") or {}), (
                    f"{conn_cfg['id']}: input key {input_key!r} missing on node {nid!r}"
                )
        for nid, node in wf.items():
            for inp_name, val in (node.get("inputs") or {}).items():
                if isinstance(val, list) and len(val) == 2 and isinstance(val[0], str) and isinstance(val[1], int):
                    assert val[0] in wf, f"{conn_cfg['id']}: node {nid}.{inp_name} links to missing node {val[0]!r}"


def test_sync_core_only_mode_disables_optional_modules_and_preserves_custom_mcp(sync_env, monkeypatch: pytest.MonkeyPatch):
    mod, store, _, db_path = sync_env
    monkeypatch.setenv("AI_STACK_MODULES", "core")
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    monkeypatch.delenv("CODE_INTERPRETER_JUPYTER_AUTH_TOKEN", raising=False)
    mod.WORKFLOWS_DIR = resolve_repo_path("comfyui/workflows/openwebui_z_image_turbo_api.json").parent

    # Seed an active vram_arbitrator filter and custom MCP to verify Day-2 deactivation.
    assert mod._sync_vram_arbitrator_filter(db_path=str(db_path)) is True
    extra_mcp = {"info": {"id": "custom-ui-mcp", "name": "Custom"}, "url": "http://example.local/mcp"}
    store["tool_server.connections"] = [
        {"info": {"id": "local-mcp-tools"}, "url": "http://mcp-tools:8002/mcp"},
        extra_mcp,
    ]
    monkeypatch.setattr(
        mod,
        "_deactivate_vram_arbitrator_filter",
        lambda db_path=str(db_path): mod._deactivate_vram_arbitrator_filter.__wrapped__(db_path)
        if hasattr(mod._deactivate_vram_arbitrator_filter, "__wrapped__")
        else None,
    )
    orig_deactivate = mod._deactivate_vram_arbitrator_filter
    # Use a fresh reference to the real function via closure
    conn = sqlite3.connect(str(db_path))
    conn.close()
    monkeypatch.setattr(mod, "_deactivate_vram_arbitrator_filter", lambda: None)
    # Reload real deactivate helper on db_path
    real_mod = load_project_module("sync_webui_config_deactivate_ref", "docker/sync_webui_config.py")
    monkeypatch.setattr(mod, "_deactivate_vram_arbitrator_filter", lambda: real_mod._deactivate_vram_arbitrator_filter(str(db_path)))

    asyncio.run(mod.sync())

    assert store["openai.enable"] is False
    assert store["rag.content_extraction_engine"] == ""
    assert store["rag.embedding_engine"] == ""
    assert store["rag.embedding_model"] == ""
    assert store["rag.enable_hybrid_search"] is False
    assert store["web.search.enable"] is False
    assert store["audio.stt.engine"] == ""
    assert store["audio.tts.engine"] == ""
    assert store["code_execution.enable"] is False
    assert store["code_interpreter.enable"] is False
    assert store["image_generation.enable"] is False
    assert store["video_generation.enable"] is False
    assert store["images.connections"] == []
    assert store["videos.connections"] == []
    assert [t["info"]["id"] for t in store["tool_server.connections"]] == ["custom-ui-mcp"]

    conn = sqlite3.connect(str(db_path))
    row = conn.execute("SELECT is_active, is_global FROM function WHERE id='vram_arbitrator'").fetchone()
    conn.close()
    assert row == (0, 0)
    assert orig_deactivate is not None


def test_sync_8gb_media_subset_loads_gguf_and_chroma_only(sync_env, monkeypatch: pytest.MonkeyPatch):
    mod, store, _, db_path = sync_env
    monkeypatch.setenv("AI_STACK_MODULES", "core,media")
    monkeypatch.setenv("COMFYUI_PIPELINES", "z-image-gguf,chroma")
    mod.WORKFLOWS_DIR = resolve_repo_path("comfyui/workflows/openwebui_z_image_turbo_gguf_api.json").parent
    orig_filter = mod._sync_vram_arbitrator_filter
    monkeypatch.setattr(mod, "_sync_vram_arbitrator_filter", lambda: orig_filter(db_path=str(db_path)))

    asyncio.run(mod.sync())

    assert store["image_generation.enable"] is True
    assert store["images.edit.enable"] is False
    assert store["video_generation.enable"] is False
    assert [c["id"] for c in store["images.connections"]] == ["comfyui-zimage-gguf", "comfyui-chroma"]
    assert store["image_generation.default_model"] == "comfyui-zimage-gguf:z-image-turbo-Q4_K_M.gguf"
    assert store["videos.connections"] == []
    # WP8: media-only install still installs active vram_arbitrator filter
    conn = sqlite3.connect(str(db_path))
    row = conn.execute("SELECT is_active, is_global FROM function WHERE id='vram_arbitrator'").fetchone()
    conn.close()
    assert row == (1, 1)


def test_sync_does_not_cripple_non_voice_chat_model_id(sync_env, monkeypatch: pytest.MonkeyPatch):
    mod, _, _, db_path = sync_env
    monkeypatch.setenv("AI_STACK_MODULES", "core,voice")
    monkeypatch.setenv("VOICE_MODEL_ID", "gemma4:e2b")
    monkeypatch.setattr(mod, "_deactivate_vram_arbitrator_filter", lambda: None)
    orig_preset = mod._sync_model_preset
    monkeypatch.setattr(mod, "_sync_model_preset", lambda **kwargs: orig_preset(**{**kwargs, "db_path": str(db_path)}))

    asyncio.run(mod.sync())
    conn = sqlite3.connect(str(db_path))
    row = conn.execute("SELECT id FROM model WHERE id='gemma4:e2b'").fetchone()
    conn.close()
    assert row is None


def test_sync_defaults_tts_voice_for_single_custom_language(sync_env, monkeypatch: pytest.MonkeyPatch):
    mod, store, _, _ = sync_env
    monkeypatch.setenv("AI_STACK_MODULES", "core,voice")
    monkeypatch.setenv("VOICE_LANGUAGES", "fr")
    monkeypatch.setenv("VOICE_MODEL_ID", "")
    monkeypatch.setattr(mod, "_deactivate_vram_arbitrator_filter", lambda: None)

    asyncio.run(mod.sync())
    assert store["audio.tts.voice"] == "siwis"


def test_sync_wp6_respects_user_edits_providers_grants_and_locked_keys(sync_env, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys):
    mod, store, _, db_path = sync_env
    mod.WORKFLOWS_DIR = resolve_repo_path("comfyui/workflows/openwebui_z_image_turbo_api.json").parent
    orig_preset = mod._sync_model_preset
    orig_filter = mod._sync_vram_arbitrator_filter
    orig_deact = mod._deactivate_vram_arbitrator_filter
    monkeypatch.setattr(mod, "_sync_model_preset", lambda **kw: orig_preset(**{**kw, "db_path": str(db_path)}))
    monkeypatch.setattr(mod, "_sync_vram_arbitrator_filter", lambda: orig_filter(db_path=str(db_path)))
    monkeypatch.setattr(mod, "_deactivate_vram_arbitrator_filter", lambda: orig_deact(db_path=str(db_path)))

    # First run on an existing v1.4.1 DB (no state file yet) with a user-added OpenAI provider
    store["openai.api_base_urls"] = ["https://api.example.com/v1"]
    store["openai.api_keys"] = ["sk-user-secret"]
    store["openai.api_configs"] = {"0": {"enable": True, "tags": [{"name": "custom"}]}}
    monkeypatch.setenv("AI_STACK_MODULES", "core,rag,heavy-llm,sandbox")
    monkeypatch.setenv("OPENAI_API_KEY", "stack-llama-key")
    monkeypatch.setenv("CODE_INTERPRETER_JUPYTER_AUTH_TOKEN", "stack-jup-token")

    asyncio.run(mod.sync())
    assert store["openai.enable"] is True
    assert store["openai.api_base_urls"] == ["http://host.docker.internal:8085/v1", "https://api.example.com/v1"]
    assert store["openai.api_keys"] == ["stack-llama-key", "sk-user-secret"]
    assert store["openai.api_configs"]["1"]["tags"] == [{"name": "custom"}]

    # State file must NEVER contain plaintext secrets
    state_raw = mod.SYNC_STATE_PATH.read_text(encoding="utf-8")
    assert "stack-llama-key" not in state_raw
    assert "stack-jup-token" not in state_raw
    assert "sk-user-secret" not in state_raw

    # User edits rag.top_k, removes public grant on qwen4-35b-a3b, and tries to weaken security-locked keys
    store["rag.top_k"] = 42
    store["ui.enable_signup"] = True
    store["code_execution.engine"] = "jupyter"
    store["web.loader.ssl_verification"] = False
    store["chat.tool_permissions.enable"] = False
    conn = sqlite3.connect(str(db_path))
    conn.execute("DELETE FROM access_grant WHERE resource_id='qwen4-35b-a3b'")
    conn.commit()
    conn.close()

    # Turn heavy-llm OFF -> user OpenAI provider survives and openai.enable stays True
    monkeypatch.setenv("AI_STACK_MODULES", "core,rag,sandbox")
    asyncio.run(mod.sync())
    out = capsys.readouterr().out
    assert "[KEEP] rag.top_k" in out
    assert store["rag.top_k"] == 42
    assert store["ui.enable_signup"] is False
    assert store["code_execution.engine"] == "pyodide"
    assert store["web.loader.ssl_verification"] is True
    assert store["chat.tool_permissions.enable"] is True
    assert store["openai.enable"] is True
    assert store["openai.api_base_urls"] == ["https://api.example.com/v1"]
    assert store["openai.api_configs"]["0"]["tags"] == [{"name": "custom"}]

    # Turn heavy-llm back ON -> user provider still survives, removed public grant stays removed
    monkeypatch.setenv("AI_STACK_MODULES", "core,rag,heavy-llm,sandbox")
    asyncio.run(mod.sync())
    assert set(store["openai.api_base_urls"]) == {"http://host.docker.internal:8085/v1", "https://api.example.com/v1"}
    conn = sqlite3.connect(str(db_path))
    grant_cnt = conn.execute("SELECT COUNT(*) FROM access_grant WHERE resource_id='qwen4-35b-a3b'").fetchone()[0]
    conn.close()
    assert grant_cnt == 0

    # --reset-managed restores rag.top_k and public grant
    asyncio.run(mod.sync(reset_managed=True))
    assert store["rag.top_k"] == 20
    conn = sqlite3.connect(str(db_path))
    grant_cnt_reset = conn.execute("SELECT COUNT(*) FROM access_grant WHERE resource_id='qwen4-35b-a3b'").fetchone()[0]
    conn.close()
    assert grant_cnt_reset == 1


def test_sync_wp9_low_ram_disables_reranker_and_respects_env(sync_env, monkeypatch: pytest.MonkeyPatch):
    mod, store, _, _ = sync_env
    monkeypatch.setenv("AI_STACK_MODULES", "core,rag")
    monkeypatch.setenv("LOW_RAM_MODE", "true")
    monkeypatch.setenv("RAG_RERANKING_MODEL", "")
    monkeypatch.setenv("ENABLE_RAG_HYBRID_SEARCH", "False")
    monkeypatch.setattr(mod, "_deactivate_vram_arbitrator_filter", lambda: None)

    asyncio.run(mod.sync())
    assert store["rag.reranking_model"] == ""
    assert store["rag.enable_hybrid_search"] is False
    assert store["rag.enable_hybrid_search_enriched_texts"] is False


def test_sync_step20_exposes_chat_models_publicly_on_create_only(sync_env, monkeypatch: pytest.MonkeyPatch):
    mod, _, _, db_path = sync_env
    monkeypatch.setenv("AI_STACK_MODULES", "core")
    monkeypatch.setenv("CHAT_MODELS", "gemma4:12b,qwen3.5:9b")
    monkeypatch.setattr(mod, "_deactivate_vram_arbitrator_filter", lambda: None)
    orig_preset = mod._sync_model_preset
    monkeypatch.setattr(mod, "_sync_model_preset", lambda **kw: orig_preset(**{**kw, "db_path": str(db_path)}))

    asyncio.run(mod.sync())
    conn = sqlite3.connect(str(db_path))
    ids = {r[0] for r in conn.execute("SELECT id FROM model").fetchall()}
    grants = {r[0] for r in conn.execute("SELECT resource_id FROM access_grant WHERE principal_id='*'").fetchall()}
    conn.execute("DELETE FROM access_grant WHERE resource_id='gemma4:12b'")
    conn.commit()
    conn.close()
    assert {"gemma4:12b", "qwen3.5:9b"}.issubset(ids)
    assert {"gemma4:12b", "qwen3.5:9b"}.issubset(grants)

    asyncio.run(mod.sync())
    conn = sqlite3.connect(str(db_path))
    cnt = conn.execute("SELECT COUNT(*) FROM access_grant WHERE resource_id='gemma4:12b'").fetchone()[0]
    conn.close()
    assert cnt == 0
