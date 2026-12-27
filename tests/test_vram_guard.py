import sys
import types

import pytest
from conftest import load_project_module


@pytest.fixture
def guard_mod(monkeypatch: pytest.MonkeyPatch):
    calls: list[str] = []

    aiohttp_stub = types.ModuleType("aiohttp")
    aiohttp_stub.web = types.SimpleNamespace(json_response=lambda data: data)

    torch_stub = types.ModuleType("torch")
    torch_stub.cuda = types.SimpleNamespace(
        is_available=lambda: True,
        mem_get_info=lambda: (1024 * 1024 * 8000, 1024 * 1024 * 12282),
        empty_cache=lambda: calls.append("empty_cache"),
        ipc_collect=lambda: calls.append("ipc_collect"),
    )

    comfy_stub = types.ModuleType("comfy")
    mm_stub = types.ModuleType("comfy.model_management")
    mm_stub.unload_all_models = lambda: calls.append("unload_all_models")
    mm_stub.soft_empty_cache = lambda force=False: calls.append(f"soft_empty_cache:{force}")

    ldm_stub = types.ModuleType("comfy.ldm")
    modules_stub = types.ModuleType("comfy.ldm.modules")
    attn_stub = types.ModuleType("comfy.ldm.modules.attention")
    attn_stub.attention_pytorch = lambda *args, **kwargs: ("pytorch_sdpa", args, kwargs)

    server_stub = types.ModuleType("server")
    server_stub.PromptServer = types.SimpleNamespace(instance=None)

    for name, mod in {
        "aiohttp": aiohttp_stub,
        "torch": torch_stub,
        "comfy": comfy_stub,
        "comfy.model_management": mm_stub,
        "comfy.ldm": ldm_stub,
        "comfy.ldm.modules": modules_stub,
        "comfy.ldm.modules.attention": attn_stub,
        "server": server_stub,
    }.items():
        monkeypatch.setitem(sys.modules, name, mod)

    guard = load_project_module(
        "ollama_vram_guard_test",
        "comfyui/custom_nodes/ollama_vram_guard/__init__.py",
    )
    guard._test_calls = calls
    return guard


def test_unload_all_ollama_models_uses_embed_fallback(guard_mod, monkeypatch: pytest.MonkeyPatch):
    calls: list[tuple[str, dict | None]] = []
    ps_count = 0

    def fake_http(url, payload=None, timeout=5.0, bearer_token=None):
        nonlocal ps_count
        calls.append((url, payload))
        if url.endswith("/api/ps"):
            ps_count += 1
            if ps_count == 1:
                return 200, {"models": [{"name": "bge-m3:latest"}]}
            return 200, {"models": []}
        if url.endswith("/api/generate"):
            return 400, {}
        if url.endswith("/api/embed"):
            return 200, {}
        return 0, {}

    monkeypatch.setattr(guard_mod, "_http_json", fake_http)
    unloaded = guard_mod.unload_all_ollama_models("http://ollama.test")
    assert unloaded == ["bge-m3:latest"]
    assert any(url.endswith("/api/embed") for url, _ in calls)


def test_unload_all_llama_server_models_reads_env_and_warns_on_401(guard_mod, monkeypatch: pytest.MonkeyPatch, caplog):
    unloads: list[dict] = []
    seen_tokens: list[str | None] = []
    checks = 0

    def fake_http(url, payload=None, timeout=5.0, bearer_token=None):
        nonlocal checks
        seen_tokens.append(bearer_token)
        if url.endswith("/models"):
            checks += 1
            state = "loaded" if checks == 1 else "unloaded"
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": state}}]}
        if url.endswith("/models/unload"):
            unloads.append(payload)
            return 200, {}
        return 0, {}

    monkeypatch.setenv("LLAMA_SERVER_API_KEY", "dynamic-env-key")
    monkeypatch.setattr(guard_mod, "_http_json", fake_http)
    unloaded = guard_mod.unload_all_llama_server_models("http://llama.test")
    assert unloaded == ["qwen4-35b-a3b"]
    assert unloads == [{"model": "qwen4-35b-a3b"}]
    assert seen_tokens[0] == "dynamic-env-key"

    monkeypatch.setattr(guard_mod, "_http_json", lambda *args, **kwargs: (401, {}))
    with caplog.at_level("WARNING"):
        assert guard_mod.unload_all_llama_server_models("http://llama.test") == []
    assert any("HTTP 401" in rec.message for rec in caplog.records)


def test_failed_unload_does_not_poll(guard_mod, monkeypatch: pytest.MonkeyPatch):
    models_calls = 0

    def fake_http(url, payload=None, timeout=5.0, bearer_token=None):
        nonlocal models_calls
        if url.endswith("/models"):
            models_calls += 1
            return 200, {"data": [{"id": "qwen4-35b-a3b", "status": {"value": "loaded"}}]}
        if url.endswith("/models/unload"):
            return 500, {}
        return 0, {}

    monkeypatch.setenv("LLAMA_SERVER_API_KEY", "dynamic-env-key")
    monkeypatch.setattr(guard_mod, "_http_json", fake_http)
    assert guard_mod.unload_all_llama_server_models("http://llama.test") == []
    assert models_calls == 1


def test_worker_queue_hook_evicts_only_on_non_none_item(guard_mod, monkeypatch: pytest.MonkeyPatch):
    evictions: list[str] = []
    monkeypatch.setattr(guard_mod, "unload_all_ollama_models", lambda *a, **kw: evictions.append("ollama") or [])
    monkeypatch.setattr(guard_mod, "unload_all_llama_server_models", lambda *a, **kw: evictions.append("llama") or [])

    class FakeQueue:
        def __init__(self, items):
            self._items = list(items)
            self.running = []
            self.pending = []

        def get(self, timeout=None):
            return self._items.pop(0)

        def task_done(self, *args, **kwargs):
            return None

        def get_current_queue_volatile(self):
            return (self.running, self.pending)

    class FakeRoutes:
        def get(self, path):
            return lambda fn: fn

    fake_server = types.SimpleNamespace(
        prompt_queue=FakeQueue([None, ("item-1", "job-id")]),
        routes=FakeRoutes(),
    )
    guard_mod.PromptServer.instance = fake_server
    guard_mod._install_server_hooks()

    assert fake_server.prompt_queue.get(timeout=0) is None
    assert evictions == []

    assert fake_server.prompt_queue.get(timeout=0) == ("item-1", "job-id")
    assert evictions == ["ollama", "llama"]


def test_task_done_hook_cleans_vram_only_when_queue_empty(guard_mod, monkeypatch: pytest.MonkeyPatch):
    cleanups: list[str] = []
    monkeypatch.setattr(guard_mod, "free_comfy_vram", lambda reason="node", **kw: cleanups.append(reason))

    class FakeQueue:
        def __init__(self):
            self.running = []
            self.pending = []

        def get(self, timeout=None):
            return None

        def task_done(self, *args, **kwargs):
            return "done"

        def get_current_queue_volatile(self):
            return (self.running, self.pending)

    class FakeRoutes:
        def get(self, path):
            return lambda fn: fn

    pq = FakeQueue()
    guard_mod.PromptServer.instance = types.SimpleNamespace(prompt_queue=pq, routes=FakeRoutes())
    guard_mod._install_server_hooks()

    # Queue still has a pending job -> skip cleanup
    pq.pending = [("job-2",)]
    assert pq.task_done() == "done"
    assert cleanups == []

    # Queue emptied -> trigger fail-safe cleanup
    pq.pending = []
    assert pq.task_done() == "done"
    assert cleanups == ["queue_empty_failsafe"]


def test_free_comfy_vram_debounces_only_failsafe(guard_mod):
    guard_mod._LAST_CLEANUP_TS = 0.0
    guard_mod.free_comfy_vram(reason="node")
    assert "unload_all_models" in guard_mod._test_calls
    count_after_node = len(guard_mod._test_calls)

    # Failsafe trigger immediately after node cleanup should skip duplicate GC sweep.
    guard_mod.free_comfy_vram(reason="queue_empty_failsafe")
    assert len(guard_mod._test_calls) == count_after_node

    # Explicit stage_switch (FreeLatentVRAM) must NEVER be debounced.
    guard_mod.free_comfy_vram(reason="stage_switch")
    assert len(guard_mod._test_calls) > count_after_node


def test_node_wrappers_and_pytorch_attention_override(guard_mod):
    guard_mod._LAST_CLEANUP_TS = 0.0
    img_out = guard_mod.FreeComfyVRAM().cleanup("img", unload_models=True)
    assert img_out == ("img",)

    lat_out = guard_mod.FreeLatentVRAM().cleanup("lat", unload_models=True)
    assert lat_out == ("lat",)

    class FakeModel:
        def __init__(self):
            self.model_options = {}

        def clone(self):
            cloned = FakeModel()
            cloned.model_options = dict(self.model_options)
            return cloned

    (patched,) = guard_mod.ModelUsePyTorchAttention().patch(FakeModel())
    override = patched.model_options["transformer_options"]["optimized_attention_override"]
    assert override(None, "q", "k", "v", heads=8)[0] == "pytorch_sdpa"
