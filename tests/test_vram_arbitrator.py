import asyncio

import pytest
from conftest import load_project_module


@pytest.fixture
def arbitrator(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    mod = load_project_module("vram_arbitrator_test", "docker/filters/vram_arbitrator.py")
    flt = mod.Filter()
    flt.valves.llama_server_api_key = "test-key"
    return flt


def test_valves_default_empty_and_reads_env_at_runtime(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("OPENAI_API_KEY", "runtime-env-key")
    mod = load_project_module("vram_arbitrator_env_test", "docker/filters/vram_arbitrator.py")
    flt = mod.Filter()
    assert flt.valves.llama_server_api_key == ""

    seen_bearers: list[str | None] = []

    def fake_http(url, payload=None, timeout=3.0, bearer=None):
        seen_bearers.append(bearer)
        if url.endswith("/models"):
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": "unloaded"}}]}
        if url.endswith("/api/ps"):
            return 200, {"models": []}
        return 200, {}

    monkeypatch.setattr(flt, "_http_json", fake_http)
    flt._arbitrate_sync("qwen4-35b-a3b")
    assert "runtime-env-key" in seen_bearers


def test_switch_to_llama_evicts_llm_but_keeps_embedding(arbitrator, monkeypatch: pytest.MonkeyPatch):
    calls: list[tuple[str, dict | None]] = []
    ps_checks = 0

    def fake_http(url, payload=None, timeout=3.0, bearer=None):
        nonlocal ps_checks
        calls.append((url, payload))
        if url.endswith("/models"):
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": "unloaded"}}]}
        if url.endswith("/api/ps"):
            ps_checks += 1
            if ps_checks == 1:
                return 200, {"models": [{"name": "gemma4:12b"}, {"name": "bge-m3:latest"}]}
            return 200, {"models": [{"name": "bge-m3:latest"}]}
        if url.endswith("/api/generate"):
            return 200, {}
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    body = asyncio.run(arbitrator.inlet({"model": "qwen4-35b-a3b"}))
    assert body == {"model": "qwen4-35b-a3b"}

    evicted = [payload["model"] for url, payload in calls if url.endswith("/api/generate") and payload]
    assert evicted == ["gemma4:12b"]


def test_custom_preset_backed_by_llama_model_routes_to_llama(arbitrator, monkeypatch: pytest.MonkeyPatch):
    calls: list[tuple[str, dict | None]] = []

    def fake_http(url, payload=None, timeout=3.0, bearer=None):
        calls.append((url, payload))
        if url.endswith("/models"):
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": "loaded"}}]}
        if url.endswith("/api/ps"):
            return 200, {"models": [{"name": "gemma4:12b"}]}
        if url.endswith("/api/generate"):
            return 200, {}
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    model_meta = {"id": "coding-assistant", "owned_by": "openai", "info": {"base_model_id": "qwen4-35b-a3b"}}
    body = asyncio.run(arbitrator.inlet({"model": "coding-assistant"}, __model__=model_meta))
    assert body == {"model": "coding-assistant"}

    # Must evict Ollama, NOT unload qwen4-35b-a3b.
    assert any(url.endswith("/api/generate") and payload == {"model": "gemma4:12b", "keep_alive": 0} for url, payload in calls)
    assert not any(url.endswith("/models/unload") for url, _ in calls)


def test_switch_to_llama_evicts_embedding_when_disabled(arbitrator, monkeypatch: pytest.MonkeyPatch):
    arbitrator.valves.preserve_embedding_models = False
    evicted: list[str] = []

    def fake_http(url, payload=None, timeout=3.0, bearer=None):
        if url.endswith("/models"):
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": "unloaded"}}]}
        if url.endswith("/api/ps"):
            return 200, {"models": [] if evicted else [{"name": "bge-m3:latest"}]}
        if url.endswith("/api/generate"):
            evicted.append(payload["model"])
            return 200, {}
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    arbitrator._arbitrate_sync("qwen4-35b-a3b")
    assert evicted == ["bge-m3:latest"]


def test_switch_to_ollama_unloads_llama_model(arbitrator, monkeypatch: pytest.MonkeyPatch):
    unloads: list[dict] = []
    checks = 0

    def fake_http(url, payload=None, timeout=3.0, bearer=None):
        nonlocal checks
        if url.endswith("/models"):
            checks += 1
            state = "loaded" if checks == 1 else "unloaded"
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": state}}]}
        if url.endswith("/models/unload"):
            unloads.append(payload)
            return 200, {}
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    arbitrator._arbitrate_sync("gemma4:12b")
    assert unloads == [{"model": "qwen4-35b-a3b"}]


def test_failed_unload_does_not_poll(arbitrator, monkeypatch: pytest.MonkeyPatch):
    models_calls = 0

    def fake_http(url, payload=None, timeout=3.0, bearer=None):
        nonlocal models_calls
        if url.endswith("/models"):
            models_calls += 1
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": "loaded"}}]}
        if url.endswith("/models/unload"):
            return 500, {}
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    arbitrator._arbitrate_sync("gemma4:12b")
    assert models_calls == 1


def test_unreachable_backend_is_non_fatal(arbitrator, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setattr(arbitrator, "_http_json", lambda *args, **kwargs: (0, {}))
    result = asyncio.run(arbitrator.inlet({"model": "gemma4:12b"}))
    assert result == {"model": "gemma4:12b"}


def test_empty_api_key_skips_llama_arbitration(arbitrator, monkeypatch: pytest.MonkeyPatch):
    arbitrator.valves.llama_server_api_key = ""
    calls: list[str] = []

    def fake_http(url, *args, **kwargs):
        calls.append(url)
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    arbitrator._arbitrate_sync("qwen4-35b-a3b")
    # ComfyUI status is checked first; llama-server is NOT queried when key is empty.
    assert calls == ["http://host.docker.internal:8188/vram_guard/status"]


def test_llama_server_401_logs_warning(arbitrator, monkeypatch: pytest.MonkeyPatch, caplog):
    monkeypatch.setattr(arbitrator, "_http_json", lambda url, *args, **kwargs: (0, {}) if "vram_guard" in url else (401, {}))
    with caplog.at_level("WARNING"):
        arbitrator._arbitrate_sync("qwen4-35b-a3b")
    assert any("HTTP 401" in rec.message for rec in caplog.records)


def test_skips_ollama_eviction_when_llama_server_unreachable(arbitrator, monkeypatch):
    calls: list[str] = []

    def fake_http(url, payload=None, timeout=1.5, bearer=""):
        calls.append(url)
        if "vram_guard" in url or url.endswith("/models"):
            return 0, {}
        return 200, {"models": [{"name": "gemma4:12b"}]}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    arbitrator.valves.llama_server_api_key = "test-key"
    arbitrator._arbitrate_sync("qwen4-35b-a3b", owned_by="openai")
    assert calls == [
        "http://host.docker.internal:8188/vram_guard/status",
        "http://host.docker.internal:8085/models",
    ]


def test_wp8_comfyui_busy_wait_reject_allow_and_media_only(arbitrator, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setattr("time.sleep", lambda _s: None)

    # 1. Busy then free (wait policy succeeds)
    checks = 0

    def busy_then_free(url, *args, **kwargs):
        nonlocal checks
        if "vram_guard" in url:
            checks += 1
            return 200, {"comfy_busy": checks < 3}
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", busy_then_free)
    arbitrator.valves.busy_policy = "wait"
    arbitrator.valves.busy_wait_seconds = 5
    res = asyncio.run(arbitrator.inlet({"model": "gemma4:12b"}))
    assert res == {"model": "gemma4:12b"}
    assert checks == 3

    # 2. Busy past limit raises out of inlet (even without llama-server key -> media-only install)
    arbitrator.valves.llama_server_api_key = ""
    arbitrator.valves.busy_wait_seconds = 0
    monkeypatch.setattr(arbitrator, "_http_json", lambda url, *a, **kw: (200, {"comfy_busy": True}))
    with pytest.raises(RuntimeError, match="rendering an image or video"):
        asyncio.run(arbitrator.inlet({"model": "gemma4:12b"}))

    # 3. Reject policy raises immediately
    arbitrator.valves.busy_policy = "reject"
    with pytest.raises(RuntimeError, match="rendering an image or video"):
        asyncio.run(arbitrator.inlet({"model": "gemma4:12b"}))

    # 4. Allow policy does not block
    arbitrator.valves.busy_policy = "allow"
    assert asyncio.run(arbitrator.inlet({"model": "gemma4:12b"})) == {"model": "gemma4:12b"}

    # 5. Endpoint down continues non-fatally
    arbitrator.valves.busy_policy = "reject"
    monkeypatch.setattr(arbitrator, "_http_json", lambda url, *a, **kw: (0, {}))
    assert asyncio.run(arbitrator.inlet({"model": "gemma4:12b"})) == {"model": "gemma4:12b"}


def test_llama_unload_timeout_logs_warning(arbitrator, monkeypatch: pytest.MonkeyPatch, caplog):
    def fake_http(url, payload=None, timeout=1.5, bearer=""):
        if url.endswith("/models"):
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": "loaded"}}]}
        if url.endswith("/models/unload"):
            return 200, {}
        return 200, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    monkeypatch.setattr("time.sleep", lambda _s: None)
    arbitrator.valves.llama_server_api_key = "test-key"
    with caplog.at_level("WARNING"):
        arbitrator._arbitrate_sync("gemma4:12b")
    assert any("Timed out waiting for llama-server to unload" in rec.message for rec in caplog.records)


def test_step21_foreign_openai_provider_does_not_evict_ollama(arbitrator, monkeypatch: pytest.MonkeyPatch):
    calls: list[tuple[str, dict | None]] = []

    def fake_http(url, payload=None, timeout=3.0, bearer=None):
        calls.append((url, payload))
        if url.endswith("/models"):
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": "unloaded"}}]}
        if url.endswith("/api/ps"):
            return 200, {"models": [{"name": "gemma4:12b"}]}
        if url.endswith("/api/generate"):
            return 200, {}
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    model_meta = {"id": "gpt-4o", "owned_by": "openai", "info": {"base_model_id": ""}}
    asyncio.run(arbitrator.inlet({"model": "gpt-4o"}, __model__=model_meta))
    assert not any(url.endswith("/api/generate") for url, _ in calls)


def test_step21_fallback_llama_model_ids_when_models_empty(arbitrator, monkeypatch: pytest.MonkeyPatch):
    evicted: list[str] = []

    def fake_http(url, payload=None, timeout=3.0, bearer=None):
        if url.endswith("/models"):
            return 200, {"data": []}
        if url.endswith("/api/ps"):
            return 200, {"models": [] if evicted else [{"name": "gemma4:12b"}]}
        if url.endswith("/api/generate"):
            evicted.append(payload["model"])
            return 200, {}
        return 0, {}

    monkeypatch.setattr(arbitrator, "_http_json", fake_http)
    arbitrator._arbitrate_sync("qwen4-35b-a3b")
    assert evicted == ["gemma4:12b"]
