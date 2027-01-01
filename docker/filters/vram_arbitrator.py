"""
title: Automatic VRAM Arbitrator (Ollama <-> llama-server <-> ComfyUI)
description: Waits or rejects chat requests while ComfyUI is rendering, and evicts conflicting LLM backends before switching between Ollama and llama-server.
version: 1.3.0
"""

import asyncio
import json
import logging
import os
import time
import urllib.error
import urllib.request

from pydantic import BaseModel, Field

logger = logging.getLogger("vram_arbitrator")


class GpuBusyError(RuntimeError):
    """Raised when ComfyUI is actively rendering and busy_policy blocks the chat request."""


class Filter:
    class Valves(BaseModel):
        priority: int = Field(default=0, description="Filter priority (0 runs first)")
        ollama_url: str = Field(
            default="http://host.docker.internal:11434",
            description="Ollama base URL",
        )
        llama_server_url: str = Field(
            default="http://host.docker.internal:8085",
            description="llama-server router URL",
        )
        comfyui_url: str = Field(
            default="http://host.docker.internal:8188",
            description="ComfyUI base URL for /vram_guard/status",
        )
        busy_policy: str = Field(
            default="wait",
            description="Action while ComfyUI is rendering: wait, reject, or allow",
        )
        busy_wait_seconds: int = Field(
            default=30,
            description="Maximum seconds to wait for ComfyUI to finish when busy_policy is wait",
        )
        llama_server_api_key: str = Field(
            default="",
            description="Optional override; leave empty to read OPENAI_API_KEY from environment at runtime",
        )
        llama_model_ids: str = Field(
            default="qwen4-35b-a3b,qwen4-35b-a3b-32k",
            description="Fallback comma-separated llama-server model IDs used when /models returns an empty list",
        )
        preserve_embedding_models: bool = Field(
            default=True,
            description="Keep small embedding models (e.g. bge-m3) in VRAM when switching to llama-server",
        )

    def __init__(self) -> None:
        self.valves = self.Valves()
        self._opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def _http_json(
        self,
        url: str,
        payload: dict | None = None,
        timeout: float = 3.0,
        bearer: str | None = None,
    ) -> tuple[int, dict]:
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        headers = {"Content-Type": "application/json"} if data is not None else {}
        if bearer:
            headers["Authorization"] = f"Bearer {bearer}"
        req = urllib.request.Request(
            url,
            data=data,
            headers=headers,
            method="POST" if data is not None else "GET",
        )
        try:
            with self._opener.open(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                return resp.status, (json.loads(raw) if raw.strip() else {})
        except urllib.error.HTTPError as exc:
            logger.debug("HTTP %s from %s", exc.code, url)
            return exc.code, {}
        except Exception as exc:
            logger.debug("Request failed for %s: %s", url, exc)
            return 0, {}

    def _check_comfyui_busy_sync(self) -> None:
        policy = (self.valves.busy_policy or "wait").strip().lower()
        if policy == "allow":
            return
        comfy_url = (self.valves.comfyui_url or "").rstrip("/")
        if not comfy_url:
            return
        status_url = f"{comfy_url}/vram_guard/status"
        code, data = self._http_json(status_url, timeout=1.5)
        if code != 200 or not isinstance(data, dict) or not data.get("comfy_busy"):
            return

        busy_msg = "The GPU is rendering an image or video. Try again in a moment."
        if policy == "reject":
            raise GpuBusyError(busy_msg)

        deadline = time.monotonic() + max(0, int(self.valves.busy_wait_seconds))
        while time.monotonic() < deadline:
            time.sleep(0.5)
            code, data = self._http_json(status_url, timeout=1.5)
            if code != 200 or not isinstance(data, dict) or not data.get("comfy_busy"):
                return
        raise GpuBusyError(busy_msg)

    def _arbitrate_sync(self, model_id: str, base_model_id: str = "", owned_by: str = "") -> None:
        self._check_comfyui_busy_sync()

        if not model_id and not base_model_id:
            return
        llama_url = self.valves.llama_server_url.rstrip("/")
        ollama_url = self.valves.ollama_url.rstrip("/")
        key = (self.valves.llama_server_api_key or os.environ.get("OPENAI_API_KEY", "")).strip()
        if not key:
            logger.warning("llama_server_api_key is empty; skipping llama-server arbitration")
            return

        status, mdata = self._http_json(f"{llama_url}/models", timeout=1.5, bearer=key)
        if status == 0:
            logger.debug("llama-server unreachable at %s; skipping arbitration", llama_url)
            return
        if status in (401, 403):
            logger.warning(
                "llama-server returned HTTP %s on %s/models (check OPENAI_API_KEY / LLAMA_SERVER_API_KEY)",
                status,
                llama_url,
            )
            return
        entries = mdata.get("data", []) if (status == 200 and isinstance(mdata, dict)) else []
        llama_ids = {e.get("id") for e in entries if e.get("id")}
        if not llama_ids and self.valves.llama_model_ids:
            llama_ids = {m.strip() for m in self.valves.llama_model_ids.split(",") if m.strip()}
        loaded_llama = [
            e.get("id")
            for e in entries
            if e.get("id")
            and (
                (e.get("status") or {}).get("value")
                if isinstance(e.get("status"), dict)
                else e.get("status")
            )
            in ("loaded", "loading")
        ]

        is_llama_target = (
            model_id in llama_ids
            or (bool(base_model_id) and base_model_id in llama_ids)
        )

        if is_llama_target:
            # Switching to llama-server: evict heavy Ollama chat models first.
            ost, ps = self._http_json(f"{ollama_url}/api/ps", timeout=1.5)
            if ost != 200:
                return
            to_evict: list[str] = []
            for model_entry in ps.get("models") or []:
                name = model_entry.get("model") or model_entry.get("name") or ""
                if not name:
                    continue
                if self.valves.preserve_embedding_models and any(
                    k in name.lower() for k in ("bge", "embed", "nomic")
                ):
                    continue
                code, _ = self._http_json(
                    f"{ollama_url}/api/generate",
                    {"model": name, "keep_alive": 0},
                    timeout=8.0,
                )
                if not (200 <= code < 300):
                    code, _ = self._http_json(
                        f"{ollama_url}/api/embed",
                        {"model": name, "input": "", "keep_alive": 0},
                        timeout=8.0,
                    )
                if 200 <= code < 300:
                    to_evict.append(name)
            if to_evict:
                evicted = False
                for _ in range(40):
                    cst, check = self._http_json(f"{ollama_url}/api/ps", timeout=1.5)
                    if cst == 200:
                        rem = {
                            (x.get("model") or x.get("name") or "")
                            for x in (check.get("models") or [])
                        }
                        if not any(n in rem for n in to_evict):
                            evicted = True
                            break
                    time.sleep(0.15)
                if not evicted:
                    logger.warning("Timed out waiting 6s for Ollama to evict %s before llama-server load", to_evict)
        else:
            # Switching to Ollama: unload any resident llama-server model first.
            if not loaded_llama:
                return
            unloaded: list[str] = []
            for mid in loaded_llama:
                code, _ = self._http_json(
                    f"{llama_url}/models/unload",
                    {"model": mid},
                    timeout=8.0,
                    bearer=key,
                )
                if not (200 <= code < 300):
                    code, _ = self._http_json(
                        f"{llama_url}/models/unload",
                        {"model_name": mid},
                        timeout=8.0,
                        bearer=key,
                    )
                if 200 <= code < 300:
                    unloaded.append(mid)
            if unloaded:
                unloaded_ok = False
                for _ in range(25):
                    cst, check = self._http_json(f"{llama_url}/models", timeout=1.5, bearer=key)
                    if cst == 200 and isinstance(check, dict):
                        still = [
                            e.get("id")
                            for e in (check.get("data") or [])
                            if (
                                (e.get("status") or {}).get("value")
                                if isinstance(e.get("status"), dict)
                                else e.get("status")
                            )
                            in ("loaded", "loading")
                        ]
                        if not still:
                            unloaded_ok = True
                            break
                    time.sleep(0.15)
                if not unloaded_ok:
                    logger.warning("Timed out waiting for llama-server to unload %s before Ollama load", unloaded)

    async def inlet(
        self,
        body: dict,
        __user__: dict | None = None,
        __model__: dict | None = None,
    ) -> dict:
        try:
            model_id = str(body.get("model") or "").strip()
            model_info = (__model__ or {}).get("info") if isinstance(__model__, dict) else None
            base_model_id = str((model_info or {}).get("base_model_id") or "").strip() if isinstance(model_info, dict) else ""
            owned_by = str((__model__ or {}).get("owned_by") or "").strip().lower() if isinstance(__model__, dict) else ""
            await asyncio.to_thread(self._arbitrate_sync, model_id, base_model_id, owned_by)
        except GpuBusyError:
            raise
        except Exception as exc:
            logger.warning("VRAM arbitration failed (non-fatal): %s", exc)
        return body
