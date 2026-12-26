import functools
import gc
import json
import logging
import os
import time
import urllib.error
import urllib.request

import comfy.model_management as mm
import torch
from aiohttp import web
from server import PromptServer

logger = logging.getLogger("ollama_vram_guard")
OLLAMA_URL = os.environ.get("OLLAMA_VRAM_GUARD_URL", "http://127.0.0.1:11434").rstrip("/")
LLAMA_SERVER_URL = os.environ.get("LLAMA_SERVER_VRAM_GUARD_URL", "http://127.0.0.1:8085").rstrip("/")

_NO_PROXY_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
_LAST_CLEANUP_TS = 0.0


def _http_json(url: str, payload: dict | None = None, timeout: float = 5.0, bearer_token: str | None = None) -> tuple[int, dict]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    if bearer_token:
        headers["Authorization"] = f"Bearer {bearer_token}"
    req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data is not None else "GET")
    try:
        with _NO_PROXY_OPENER.open(req, timeout=timeout) as resp:
            body = resp.read().decode("utf-8", errors="replace")
            return resp.status, (json.loads(body) if body.strip() else {})
    except urllib.error.HTTPError as e:
        logger.debug("HTTP %s from %s", e.code, url)
        return e.code, {}
    except Exception as e:
        logger.debug("Request failed for %s: %s", url, e)
        return 0, {}


def unload_all_ollama_models(ollama_url: str = OLLAMA_URL) -> list[str]:
    """Evicts every model currently resident in Ollama (both LLMs and embedding models)."""
    status, ps_data = _http_json(f"{ollama_url}/api/ps", timeout=2.0)
    if status != 200:
        return []

    models = ps_data.get("models", []) or []
    unloaded: list[str] = []
    for entry in models:
        name = entry.get("model") or entry.get("name")
        if not name:
            continue
        # Try standard LLM unload first; fall back to /api/embed for embedding-only models like bge-m3.
        code, _ = _http_json(f"{ollama_url}/api/generate", {"model": name, "keep_alive": 0}, timeout=8.0)
        if not (200 <= code < 300):
            code, _ = _http_json(f"{ollama_url}/api/embed", {"model": name, "input": "", "keep_alive": 0}, timeout=8.0)
        if 200 <= code < 300:
            unloaded.append(name)

    if unloaded:
        for _ in range(16):
            st, check = _http_json(f"{ollama_url}/api/ps", timeout=1.5)
            if st == 200 and not (check.get("models") or []):
                break
            time.sleep(0.2)
        if torch.cuda.is_available():
            free_mb = torch.cuda.mem_get_info()[0] / (1024 * 1024)
            print(f"[OllamaVRAMGuard] Evicted Ollama models {unloaded} -> CUDA free: {free_mb:.0f} MiB", flush=True)
    return unloaded


def unload_all_llama_server_models(llama_url: str = LLAMA_SERVER_URL, api_key: str | None = None) -> list[str]:
    """Evicts every model currently loaded in llama-server Router Mode (/models -> /models/unload)."""
    raw_key = api_key if api_key is not None else os.environ.get("LLAMA_SERVER_API_KEY", "")
    token = raw_key.strip() or None
    if token is None:
        logger.debug("LLAMA_SERVER_API_KEY is empty; querying llama-server without Authorization header")
    status, data = _http_json(f"{llama_url}/models", timeout=2.0, bearer_token=token)
    if status in (401, 403):
        logger.warning(
            "llama-server returned HTTP %s on %s/models (set LLAMA_SERVER_API_KEY before launching ComfyUI)",
            status,
            llama_url,
        )
        return []
    if status != 200:
        return []

    entries = data.get("data", []) if isinstance(data, dict) else []
    unloaded: list[str] = []
    for entry in entries:
        model_id = entry.get("id")
        state = (entry.get("status") or {}).get("value") if isinstance(entry.get("status"), dict) else entry.get("status")
        if not model_id or state not in ("loaded", "loading"):
            continue
        code, _ = _http_json(f"{llama_url}/models/unload", {"model": model_id}, timeout=8.0, bearer_token=token)
        if not (200 <= code < 300):
            code, _ = _http_json(f"{llama_url}/models/unload", {"model_name": model_id}, timeout=8.0, bearer_token=token)
        if 200 <= code < 300:
            unloaded.append(model_id)

    if unloaded:
        for _ in range(20):
            st, check = _http_json(f"{llama_url}/models", timeout=1.5, bearer_token=token)
            if st == 200 and isinstance(check, dict):
                still_loaded = [
                    e.get("id") for e in (check.get("data") or [])
                    if ((e.get("status") or {}).get("value") if isinstance(e.get("status"), dict) else e.get("status")) in ("loaded", "loading")
                ]
                if not still_loaded:
                    break
            time.sleep(0.25)
        if torch.cuda.is_available():
            free_mb = torch.cuda.mem_get_info()[0] / (1024 * 1024)
            print(f"[OllamaVRAMGuard] Evicted llama-server models {unloaded} -> CUDA free: {free_mb:.0f} MiB", flush=True)
    return unloaded


def free_comfy_vram(reason: str = "node") -> float:
    """Releases all ComfyUI cached models and CUDA memory back to the OS/Ollama."""
    global _LAST_CLEANUP_TS
    now = time.monotonic()
    # Avoid duplicate full GC sweep if FreeComfyVRAM node already freed memory < 1.5s ago.
    if reason == "queue_empty_failsafe" and (now - _LAST_CLEANUP_TS) < 1.5:
        if torch.cuda.is_available():
            return torch.cuda.mem_get_info()[0] / (1024 * 1024)
        return 0.0

    mm.unload_all_models()
    mm.soft_empty_cache(force=True)
    gc.collect()
    _LAST_CLEANUP_TS = time.monotonic()
    if torch.cuda.is_available():
        torch.cuda.empty_cache()
        torch.cuda.ipc_collect()
        free_mb = torch.cuda.mem_get_info()[0] / (1024 * 1024)
        print(f"[OllamaVRAMGuard] Freed ComfyUI VRAM ({reason}) -> CUDA free: {free_mb:.0f} MiB", flush=True)
        return free_mb
    return 0.0


def _evict_llm_backends() -> None:
    """Evict resident Ollama and llama-server models on the prompt_worker thread (off aiohttp loop)."""
    try:
        unload_all_ollama_models(OLLAMA_URL)
    except Exception as exc:
        logger.warning("Ollama pre-execution unload failed (non-fatal): %s", exc)
    try:
        unload_all_llama_server_models(LLAMA_SERVER_URL)
    except Exception as exc:
        logger.warning("llama-server pre-execution unload failed (non-fatal): %s", exc)


def _install_server_hooks():
    srv = PromptServer.instance
    if srv is None:
        return

    # 1. Pre-execution LLM eviction + fail-safe post-task cleanup on PromptQueue (background worker thread).
    pq = getattr(srv, "prompt_queue", None)
    if pq is not None and not getattr(pq, "_vram_guard_get_wrapped", False):
        orig_get = pq.get

        @functools.wraps(orig_get)
        def _wrapped_get(*args, **kwargs):
            queue_item = orig_get(*args, **kwargs)
            if queue_item is not None:
                _evict_llm_backends()
            return queue_item

        pq.get = _wrapped_get
        pq._vram_guard_get_wrapped = True
        print(f"[OllamaVRAMGuard] Registered worker-thread LLM eviction hook on PromptQueue.get ({OLLAMA_URL})", flush=True)

    # 2. Fail-safe post-task cleanup: releases VRAM even on workflow error, OOM, or user cancel.
    if pq is not None and not getattr(pq, "_vram_guard_wrapped", False):
        orig_task_done = pq.task_done

        @functools.wraps(orig_task_done)
        def _wrapped_task_done(*args, **kwargs):
            try:
                return orig_task_done(*args, **kwargs)
            finally:
                try:
                    running, queued = pq.get_current_queue_volatile()
                    if not running and not queued:
                        free_comfy_vram(reason="queue_empty_failsafe")
                except Exception as exc:
                    logger.warning("Post-task VRAM cleanup failed: %s", exc)

        pq.task_done = _wrapped_task_done
        pq._vram_guard_wrapped = True
        print("[OllamaVRAMGuard] Registered fail-safe PromptQueue.task_done VRAM cleanup hook", flush=True)

    # 3. Live queue and CUDA VRAM status endpoint for health monitoring.
    try:
        @srv.routes.get("/vram_guard/status")
        async def _vram_guard_status(_request):
            running, queued = ([], [])
            if getattr(srv, "prompt_queue", None) is not None:
                running, queued = srv.prompt_queue.get_current_queue_volatile()
            free_mb, total_mb = (0.0, 0.0)
            if torch.cuda.is_available():
                free_b, total_b = torch.cuda.mem_get_info()
                free_mb = round(free_b / (1024 * 1024), 1)
                total_mb = round(total_b / (1024 * 1024), 1)
            return web.json_response({
                "comfy_busy": bool(running or queued),
                "running_count": len(running),
                "queued_count": len(queued),
                "cuda_free_mib": free_mb,
                "cuda_total_mib": total_mb,
            })
    except Exception as exc:
        logger.warning("Could not register /vram_guard/status route: %s", exc)


try:
    _install_server_hooks()
except Exception as exc:
    logger.warning("Could not initialize OllamaVRAMGuard hooks: %s", exc)


class FreeComfyVRAM:
    """Place between VAEDecode and SaveImage/CreateVideo to release VRAM right after decoding."""

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "images": ("IMAGE",),
                "unload_models": ("BOOLEAN", {"default": True}),
            }
        }

    RETURN_TYPES = ("IMAGE",)
    RETURN_NAMES = ("images",)
    FUNCTION = "cleanup"
    CATEGORY = "VRAM Guard"

    @classmethod
    def IS_CHANGED(cls, **kwargs):
        return float("nan")

    def cleanup(self, images, unload_models=True):
        if unload_models:
            free_comfy_vram(reason="node")
        return (images,)


class UnloadOllamaVRAM:
    """Optional explicit pass-through node for manual ComfyUI graphs."""

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "text": ("STRING", {"default": "", "multiline": True}),
                "ollama_url": ("STRING", {"default": OLLAMA_URL}),
            }
        }

    RETURN_TYPES = ("STRING",)
    RETURN_NAMES = ("text",)
    FUNCTION = "evict"
    CATEGORY = "VRAM Guard"

    @classmethod
    def IS_CHANGED(cls, **kwargs):
        return float("nan")

    def evict(self, text, ollama_url=OLLAMA_URL):
        unload_all_ollama_models(ollama_url)
        unload_all_llama_server_models()
        return (text,)


class FreeLatentVRAM:
    """Place between dual-expert samplers (e.g. Wan 2.2 High-Noise -> Low-Noise) to evict the first expert first."""

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "samples": ("LATENT",),
                "unload_models": ("BOOLEAN", {"default": True}),
            }
        }

    RETURN_TYPES = ("LATENT",)
    RETURN_NAMES = ("samples",)
    FUNCTION = "cleanup"
    CATEGORY = "VRAM Guard"

    @classmethod
    def IS_CHANGED(cls, **kwargs):
        return float("nan")

    def cleanup(self, samples, unload_models=True):
        if unload_models:
            free_comfy_vram(reason="stage_switch")
        return (samples,)


class ModelUsePyTorchAttention:
    """Forces PyTorch SDPA on one model to avoid SageAttention NaNs while keeping --use-sage-attention active globally."""

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "model": ("MODEL",),
            }
        }

    RETURN_TYPES = ("MODEL",)
    RETURN_NAMES = ("model",)
    FUNCTION = "patch"
    CATEGORY = "VRAM Guard"

    def patch(self, model):
        from comfy.ldm.modules.attention import attention_pytorch

        m = model.clone()
        m.model_options = dict(m.model_options)
        t_opts = dict(m.model_options.get("transformer_options") or {})

        def _pytorch_override(func, *args, **kwargs):
            return attention_pytorch(*args, **kwargs)

        t_opts["optimized_attention_override"] = _pytorch_override
        m.model_options["transformer_options"] = t_opts
        return (m,)


NODE_CLASS_MAPPINGS = {
    "FreeComfyVRAM": FreeComfyVRAM,
    "FreeLatentVRAM": FreeLatentVRAM,
    "UnloadOllamaVRAM": UnloadOllamaVRAM,
    "ModelUsePyTorchAttention": ModelUsePyTorchAttention,
}

NODE_DISPLAY_NAME_MAPPINGS = {
    "FreeComfyVRAM": "Free ComfyUI VRAM (After Decode)",
    "FreeLatentVRAM": "Free ComfyUI VRAM (Between Stages)",
    "UnloadOllamaVRAM": "Unload Ollama VRAM (Pre-Render)",
    "ModelUsePyTorchAttention": "Use PyTorch Attention (SageAttention NaN-Fix)",
}
