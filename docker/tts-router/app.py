import asyncio
import gc
import io
import json
import logging
import os
import subprocess
import threading
import time
import wave
from collections import OrderedDict
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Literal

import httpx
from fastapi import FastAPI, HTTPException, Response
from lingua import IsoCode639_1, Language, LanguageDetector, LanguageDetectorBuilder
from pydantic import BaseModel, Field

try:
    from piper_tts import PiperVoice, SynthesisConfig
except ImportError:
    try:
        from piper import PiperVoice, SynthesisConfig
    except ImportError:
        PiperVoice = None  # type: ignore[assignment]
        SynthesisConfig = None  # type: ignore[assignment]

logger = logging.getLogger("tts_router")

SPEACHES_BASE_URL = os.environ.get("SPEACHES_BASE_URL", "http://speaches:8000").rstrip("/")
MODELS_DIR = Path(os.environ.get("PIPER_MODELS_DIR", "/models"))
MAX_CACHED_PIPER_VOICES = int(os.environ.get("MAX_CACHED_PIPER_VOICES", "4"))
FFMPEG_TIMEOUT_SECONDS = int(os.environ.get("FFMPEG_TIMEOUT_SECONDS", "30"))

EN_MODEL = os.environ.get("TTS_EN_MODEL", "speaches-ai/Kokoro-82M-v1.0-ONNX")

# Local Piper ONNX models (0 MiB VRAM, CPU inference).
PIPER_VOICES: dict[str, tuple[str, str]] = {
    "lila": ("de_DE-lila_hokuspokus-high.onnx", "de"),
    "ramona": ("de_DE-ramona-low.onnx", "de"),
    "thorsten": ("de_DE-thorsten-high.onnx", "de"),
    "amy": ("en_US-amy-medium.onnx", "en"),
    "antalia": ("tr_TR-antalia-medium.onnx", "tr"),
    "fettah": ("tr_TR-fettah-medium.onnx", "tr"),
}

# Speaches Kokoro English voices (female and male).
KOKORO_VOICES = {
    "af_heart", "af_bella", "af_nova", "af_sarah", "af_sky", "af_alloy", "af_nicole",
    "bf_emma", "bf_alice", "bf_isabella", "bf_lily",
    "am_adam", "am_michael", "am_echo", "am_eric", "am_liam", "am_onyx", "am_fenrir",
    "bm_george", "bm_daniel", "bm_lewis", "bm_fable",
}

# Voices exposed in Open WebUI's dropdown (/v1/audio/voices).
CATALOG_VOICES: list[dict[str, str]] = [
    {"id": "auto", "name": "Auto Female - Fast (DE Ramona / EN Amy / TR Antalia)"},
    {"id": "auto_hq", "name": "Auto Female - High Quality (DE Lila / EN Heart / TR Antalia)"},
    {"id": "auto_male", "name": "Auto Male (DE Thorsten / EN Adam / TR Fettah)"},
    {"id": "ramona", "name": "German - Ramona (Female, Fast)"},
    {"id": "lila", "name": "German - Lila (Female, High)"},
    {"id": "thorsten", "name": "German - Thorsten (Male, High)"},
    {"id": "amy", "name": "English - Amy (Female, US, Fast)"},
    {"id": "antalia", "name": "Turkish - Antalia (Female, Medium)"},
    {"id": "fettah", "name": "Turkish - Fettah (Male, Medium)"},
    {"id": "af_heart", "name": "English - Heart (Female, US, Kokoro HQ)"},
    {"id": "af_bella", "name": "English - Bella (Female, US, Kokoro)"},
    {"id": "af_nova", "name": "English - Nova (Female, US, Kokoro)"},
    {"id": "af_sarah", "name": "English - Sarah (Female, US, Kokoro)"},
    {"id": "bf_emma", "name": "English - Emma (Female, UK, Kokoro)"},
    {"id": "am_adam", "name": "English - Adam (Male, US, Kokoro)"},
    {"id": "am_michael", "name": "English - Michael (Male, US, Kokoro)"},
    {"id": "bm_george", "name": "English - George (Male, UK, Kokoro)"},
]

VOICE_ALIASES: dict[str, str] = {
    "auto_female": "auto",
    "de": "lila",
    "de_female": "lila",
    "de_male": "thorsten",
    "tr": "antalia",
    "tr_female": "antalia",
    "tr_male": "fettah",
    "en": "amy",
    "en_female": "amy",
    "en_male": "am_adam",
}

FORMAT_MIME = {
    "mp3": "audio/mpeg",
    "wav": "audio/wav",
    "opus": "audio/opus",
    "flac": "audio/flac",
    "aac": "audio/aac",
    "pcm": "audio/pcm",
}

_VOICE_CACHE: OrderedDict[str, Any] = OrderedDict()
_SYNTH_LOCK = threading.Lock()
_MODEL_PRESENCE_CACHE: dict[tuple[Path, str], bool] = {}
_EXTRA_VOICES_CACHE: tuple[tuple[Path, int, int] | None, dict[str, tuple[str, str]], list[dict[str, str]]] = (
    None,
    {},
    [],
)

_DETECTOR_LOCK = threading.Lock()
_DETECTOR_CACHE: dict[tuple[str, ...], LanguageDetector] = {}
_LANG_MEMORY_LOCK = threading.Lock()
_LAST_DETECTED_LANG: tuple[str, float] | None = None
LANG_MEMORY_TTL_SECONDS = 60.0
MIN_LETTERS_FOR_DETECTION = 4
MIN_CONFIDENCE_MARGIN = 0.002


def reset_language_memory() -> None:
    """Clear the shared 60-second short-term language memory."""
    global _LAST_DETECTED_LANG
    with _LANG_MEMORY_LOCK:
        _LAST_DETECTED_LANG = None


def _filter_available_enabled() -> bool:
    return os.environ.get("TTS_FILTER_AVAILABLE_VOICES", "false").strip().lower() in ("1", "true", "yes")


def _enabled_voice_languages() -> list[str]:
    """Return enabled language codes in the exact order specified by VOICE_LANGUAGES."""
    raw = os.environ.get("VOICE_LANGUAGES", "de,en,tr")
    ordered: list[str] = []
    for item in raw.split(","):
        code = item.strip().lower()
        if code and code not in ordered:
            ordered.append(code)
    return ordered or ["de", "en", "tr"]


def _code_to_lingua(code: str) -> Language | None:
    iso = getattr(IsoCode639_1, code.upper(), None)
    if iso is None:
        return None
    try:
        return Language.from_iso_code_639_1(iso)
    except Exception:
        return None


def _get_language_detector(enabled_langs: list[str]) -> LanguageDetector | None:
    key = tuple(enabled_langs)
    with _DETECTOR_LOCK:
        if key in _DETECTOR_CACHE:
            return _DETECTOR_CACHE[key]
        lingua_langs = [lang for code in enabled_langs if (lang := _code_to_lingua(code)) is not None]
        if len(lingua_langs) < 2:
            return None
        # Standard mode (not low-accuracy mode) for accurate short-utterance detection.
        detector = LanguageDetectorBuilder.from_languages(*lingua_langs).build()
        _DETECTOR_CACHE[key] = detector
        return detector


def _load_extra_voices() -> tuple[dict[str, tuple[str, str]], list[dict[str, str]]]:
    """Load optional custom Piper voices from MODELS_DIR/voices.json, cached by mtime_ns and size."""
    global _EXTRA_VOICES_CACHE
    sidecar = MODELS_DIR / "voices.json"
    try:
        st = sidecar.stat()
    except OSError:
        _EXTRA_VOICES_CACHE = (None, {}, [])
        return {}, []
    if not sidecar.is_file():
        _EXTRA_VOICES_CACHE = (None, {}, [])
        return {}, []

    sig = (MODELS_DIR, st.st_mtime_ns, st.st_size)
    if _EXTRA_VOICES_CACHE[0] == sig:
        return _EXTRA_VOICES_CACHE[1], _EXTRA_VOICES_CACHE[2]

    try:
        raw = json.loads(sidecar.read_text(encoding="utf-8"))
    except Exception as exc:
        logger.warning("Failed to parse %s: %s", sidecar, exc)
        _EXTRA_VOICES_CACHE = (sig, {}, [])
        return {}, []
    if not isinstance(raw, dict):
        _EXTRA_VOICES_CACHE = (sig, {}, [])
        return {}, []
    extra_piper: dict[str, tuple[str, str]] = {}
    extra_catalog: list[dict[str, str]] = []
    for vid, meta in raw.items():
        if not isinstance(vid, str) or not isinstance(meta, dict):
            continue
        key = vid.strip().lower()
        model_file = str(meta.get("file") or "").strip()
        lang = str(meta.get("lang") or "en").strip().lower()
        display = str(meta.get("name") or f"{lang.upper()} - {key}").strip()
        if not key or not model_file:
            continue
        extra_piper[key] = (model_file, lang)
        extra_catalog.append({"id": key, "name": display})
    _EXTRA_VOICES_CACHE = (sig, extra_piper, extra_catalog)
    return extra_piper, extra_catalog


def _all_piper_voices() -> dict[str, tuple[str, str]]:
    extra_piper, _ = _load_extra_voices()
    if not extra_piper:
        return PIPER_VOICES
    merged = dict(PIPER_VOICES)
    merged.update(extra_piper)
    return merged


def _visible_catalog_voices() -> list[dict[str, str]]:
    extra_piper, extra_catalog = _load_extra_voices()
    full_catalog = list(CATALOG_VOICES) + [
        entry for entry in extra_catalog if entry["id"] not in {v["id"] for v in CATALOG_VOICES}
    ]
    if not _filter_available_enabled():
        return full_catalog

    all_piper = dict(PIPER_VOICES)
    all_piper.update(extra_piper)
    langs = _enabled_voice_languages()
    en_enabled = "en" in langs

    available_non_auto: list[dict[str, str]] = []
    for entry in full_catalog:
        vid = entry["id"]
        if vid in ("auto", "auto_hq", "auto_male"):
            continue
        if vid in all_piper:
            model_file, lang = all_piper[vid]
            if lang in langs and _has_piper_model(model_file):
                available_non_auto.append(entry)
        elif vid in KOKORO_VOICES:
            if en_enabled:
                available_non_auto.append(entry)

    if not available_non_auto:
        return []
    if len(available_non_auto) <= 1:
        return available_non_auto
    auto_entries = [e for e in CATALOG_VOICES if e["id"] in ("auto", "auto_hq", "auto_male")]
    return auto_entries + available_non_auto


def _has_piper_model(model_file: str) -> bool:
    key = (MODELS_DIR, model_file)
    if _MODEL_PRESENCE_CACHE.get(key) is True:
        return True
    present = (MODELS_DIR / model_file).is_file()
    if present:
        _MODEL_PRESENCE_CACHE[key] = True
    return present


def _first_installed_piper(
    all_piper: dict[str, tuple[str, str]],
    preferred_lang: str,
    enabled_langs: list[str],
) -> tuple[str, str, str, str] | None:
    for vid, (mfile, mlang) in all_piper.items():
        if mlang == preferred_lang and _has_piper_model(mfile):
            return ("piper", mfile, vid, mlang)
    for vid, (mfile, mlang) in all_piper.items():
        if mlang in enabled_langs and _has_piper_model(mfile):
            return ("piper", mfile, vid, mlang)
    return None


class SpeechRequest(BaseModel):
    input: str = Field(..., max_length=10_000)
    model: str | None = None
    voice: str = "auto"
    response_format: Literal["mp3", "wav", "opus", "flac", "aac", "pcm"] = "mp3"
    speed: float = Field(default=1.0, ge=0.5, le=2.0)


def _preload_default_voices() -> None:
    """Warm up to MAX_CACHED_PIPER_VOICES installed Piper voices from enabled languages on startup."""
    all_piper = _all_piper_voices()
    enabled = _enabled_voice_languages()
    candidates: list[tuple[str, str]] = []
    for key in ("ramona", "amy", "antalia"):
        if key in all_piper:
            mfile, mlang = all_piper[key]
            if mlang in enabled and (MODELS_DIR / mfile).is_file():
                candidates.append((key, mfile))
    for key, (mfile, mlang) in all_piper.items():
        if len(candidates) >= max(1, MAX_CACHED_PIPER_VOICES):
            break
        if mlang in enabled and (MODELS_DIR / mfile).is_file() and all(k != key for k, _ in candidates):
            candidates.append((key, mfile))
    for key, model_file in candidates[: max(1, MAX_CACHED_PIPER_VOICES)]:
        try:
            with _SYNTH_LOCK:
                _get_piper_voice(model_file)
        except Exception as exc:
            logger.warning("Failed to preload Piper voice '%s' (%s): %s", key, model_file, exc)


@asynccontextmanager
async def _lifespan(fastapi_app: FastAPI):
    client = httpx.AsyncClient(timeout=120.0, trust_env=False)
    fastapi_app.state.http_client = client
    enabled = _enabled_voice_languages()
    if len(enabled) > 1:
        _get_language_detector(enabled)
    threading.Thread(target=_preload_default_voices, daemon=True).start()
    try:
        yield
    finally:
        await client.aclose()


app = FastAPI(title="Local Multi-Voice TTS Router", lifespan=_lifespan)


AUTO_VOICE_PREFS: dict[str, dict[str, Any]] = {
    "auto_male": {
        "tr": [("piper", "fettah"), ("piper", "antalia")],
        "en": [("speaches", "am_adam")],
        "de": [("piper", "thorsten"), ("speaches", "am_adam"), ("piper", "ramona")],
        "final": "thorsten",
    },
    "auto_hq": {
        "tr": [("piper", "antalia")],
        "en": [("speaches", "af_heart")],
        "de": [("piper", "lila"), ("speaches", "af_heart"), ("piper", "ramona")],
        "final": "lila",
    },
    "auto": {
        "tr": [("piper", "antalia")],
        "en": [("piper_if_present", "amy"), ("speaches", "af_heart")],
        "de": [("piper", "ramona"), ("piper", "lila")],
        "final": "ramona",
    },
}


def _fallback_language(enabled: list[str]) -> str:
    now = time.monotonic()
    with _LANG_MEMORY_LOCK:
        if _LAST_DETECTED_LANG is not None:
            lang, ts = _LAST_DETECTED_LANG
            if lang in enabled and (now - ts) <= LANG_MEMORY_TTL_SECONDS:
                return lang
    return enabled[0]


def detect_language(text: str) -> str:
    global _LAST_DETECTED_LANG
    enabled = _enabled_voice_languages()
    if len(enabled) == 1:
        return enabled[0]

    letter_count = sum(1 for ch in text if ch.isalpha())
    if letter_count < MIN_LETTERS_FOR_DETECTION:
        return _fallback_language(enabled)

    detector = _get_language_detector(enabled)
    if detector is None:
        return _fallback_language(enabled)

    confidences = detector.compute_language_confidence_values(text)
    if not confidences:
        return _fallback_language(enabled)

    top = confidences[0]
    runner_up_val = confidences[1].value if len(confidences) > 1 else 0.0
    if (top.value - runner_up_val) < MIN_CONFIDENCE_MARGIN:
        return _fallback_language(enabled)

    detected_code = top.language.iso_code_639_1.name.lower()
    if detected_code not in enabled:
        return _fallback_language(enabled)

    with _LANG_MEMORY_LOCK:
        _LAST_DETECTED_LANG = (detected_code, time.monotonic())
    return detected_code


def _pick_auto_candidate(
    candidates: list[tuple[str, str]],
    all_piper: dict[str, tuple[str, str]],
    en_allowed: bool,
    filter_enabled: bool,
) -> tuple[str, str, str, str] | None:
    for kind, vid in candidates:
        if kind == "speaches":
            if en_allowed:
                return ("speaches", EN_MODEL, vid, "en")
            continue
        if vid not in all_piper:
            continue
        mfile, mlang = all_piper[vid]
        if _has_piper_model(mfile) or (kind == "piper" and not filter_enabled):
            return ("piper", mfile, vid, mlang)
    return None


def resolve_target(requested_voice: str, text: str) -> tuple[str, str, str, str]:
    key = (requested_voice or "auto").strip().lower()
    key = VOICE_ALIASES.get(key, key)
    all_piper = _all_piper_voices()

    if key in all_piper:
        model_file, lang = all_piper[key]
        return ("piper", model_file, key, lang)

    if key in KOKORO_VOICES:
        return ("speaches", EN_MODEL, key, "en")

    lang = detect_language(text)
    enabled_langs = _enabled_voice_languages()
    filter_enabled = _filter_available_enabled()
    en_allowed = ("en" in enabled_langs) or not filter_enabled
    if len(enabled_langs) == 1 and filter_enabled:
        lang = enabled_langs[0]

    prefs = AUTO_VOICE_PREFS.get(key, AUTO_VOICE_PREFS["auto"])
    if lang not in ("de", "en", "tr"):
        fallback = _first_installed_piper(all_piper, lang, enabled_langs)
        if fallback is not None:
            return fallback

    if lang in ("tr", "en"):
        picked = _pick_auto_candidate(prefs[lang], all_piper, en_allowed, filter_enabled)
        if picked is not None:
            return picked

    picked = _pick_auto_candidate(prefs["de"], all_piper, en_allowed, filter_enabled)
    if picked is not None:
        return picked

    fallback = _first_installed_piper(all_piper, lang, enabled_langs)
    if fallback is not None:
        return fallback

    if en_allowed:
        if key == "auto" and "amy" in all_piper and _has_piper_model(all_piper["amy"][0]):
            return ("piper", all_piper["amy"][0], "amy", "en")
        speaches_vid = "am_adam" if key == "auto_male" else "af_heart"
        return ("speaches", EN_MODEL, speaches_vid, "en")

    final_vid = prefs["final"]
    return ("piper", all_piper[final_vid][0], final_vid, "de")


def _get_piper_voice(model_file: str) -> Any:
    """Load and LRU-cache a Piper voice (caller must hold _SYNTH_LOCK)."""
    if PiperVoice is None:
        raise RuntimeError("piper-tts is not installed in this container")
    if model_file in _VOICE_CACHE:
        _VOICE_CACHE.move_to_end(model_file)
        return _VOICE_CACHE[model_file]

    model_path = MODELS_DIR / model_file
    if not model_path.is_file():
        raise FileNotFoundError(f"Piper model not found: {model_path}")

    while len(_VOICE_CACHE) >= max(1, MAX_CACHED_PIPER_VOICES):
        _VOICE_CACHE.popitem(last=False)
        gc.collect()

    voice = PiperVoice.load(str(model_path))
    _VOICE_CACHE[model_file] = voice
    return voice


def _encode_wav_bytes(wav_bytes: bytes, response_format: str) -> tuple[bytes, str]:
    fmt = (response_format or "mp3").strip().lower()
    if fmt == "wav":
        return wav_bytes, FORMAT_MIME["wav"]

    ffmpeg_args: dict[str, list[str]] = {
        "mp3": ["-f", "mp3", "-codec:a", "libmp3lame", "-b:a", "64k", "-compression_level", "0"],
        "opus": ["-f", "opus", "-codec:a", "libopus", "-b:a", "48k"],
        "flac": ["-f", "flac", "-codec:a", "flac"],
        "aac": ["-f", "adts", "-codec:a", "aac", "-b:a", "96k"],
        "pcm": ["-f", "s16le", "-acodec", "pcm_s16le"],
    }
    if fmt not in ffmpeg_args:
        fmt = "mp3"

    try:
        proc = subprocess.run(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", "pipe:0", *ffmpeg_args[fmt], "pipe:1"],
            input=wav_bytes,
            capture_output=True,
            check=False,
            timeout=FFMPEG_TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"ffmpeg encoding to {fmt} timed out after {FFMPEG_TIMEOUT_SECONDS}s") from exc

    if proc.returncode != 0 or not proc.stdout:
        raise RuntimeError(f"ffmpeg encoding to {fmt} failed: {proc.stderr.decode('utf-8', 'ignore')[:300]}")
    return proc.stdout, FORMAT_MIME[fmt]


def _synthesize_piper_sync(model_file: str, text: str, speed: float, response_format: str) -> tuple[bytes, str]:
    clamped_speed = max(0.5, min(2.0, float(speed or 1.0)))
    buf = io.BytesIO()
    # Serialize Piper/espeak-ng loading and synthesis because libespeak-ng uses non-thread-safe global state.
    with _SYNTH_LOCK:
        voice = _get_piper_voice(model_file)
        base_length_scale = 1.0
        cfg = getattr(voice, "config", None)
        if cfg is not None and getattr(cfg, "length_scale", None):
            base_length_scale = float(cfg.length_scale)
        length_scale = base_length_scale / clamped_speed

        with wave.open(buf, "wb") as wav_file:
            if hasattr(voice, "synthesize_wav"):
                if SynthesisConfig is not None:
                    syn_cfg = SynthesisConfig(length_scale=length_scale)
                    voice.synthesize_wav(text, wav_file, syn_config=syn_cfg)
                else:
                    if clamped_speed != 1.0:
                        logger.warning("SynthesisConfig unavailable; speed=%.2f ignored for %s", clamped_speed, model_file)
                    voice.synthesize_wav(text, wav_file)
            else:
                voice.synthesize(text, wav_file, length_scale=length_scale)

    return _encode_wav_bytes(buf.getvalue(), response_format)


@app.get("/health")
async def health() -> dict[str, Any]:
    voices = _visible_catalog_voices()
    return {
        "status": "ok",
        "languages": sorted(_enabled_voice_languages()),
        "voices": [v["id"] for v in voices],
    }


@app.get("/v1/models")
async def list_models() -> dict[str, Any]:
    return {
        "object": "list",
        "data": [
            {"id": "auto-tts", "object": "model", "owned_by": "local"},
            {"id": "auto-de-en-tr", "object": "model", "owned_by": "local"},
            {"id": "auto-de-en", "object": "model", "owned_by": "local"},
            {"id": EN_MODEL, "object": "model", "owned_by": "speaches-ai"},
        ],
    }


@app.get("/v1/audio/voices")
async def list_voices() -> dict[str, Any]:
    return {"voices": _visible_catalog_voices()}


@app.post("/v1/audio/speech")
async def synthesize(payload: SpeechRequest) -> Response:
    text = payload.input.strip()
    if not text:
        raise HTTPException(status_code=400, detail="Missing 'input' text")

    backend, target_model, target_voice, lang = resolve_target(payload.voice, text)

    if backend == "piper":
        try:
            audio_bytes, content_type = await asyncio.to_thread(
                _synthesize_piper_sync, target_model, text, payload.speed, payload.response_format
            )
        except FileNotFoundError as exc:
            logger.warning("Requested Piper model missing for voice '%s': %s", target_voice, exc)
            raise HTTPException(status_code=503, detail="Requested local Piper voice model is unavailable") from exc
        except Exception as exc:
            logger.exception("Piper synthesis failed for voice '%s'", target_voice)
            raise HTTPException(status_code=500, detail="Local Piper synthesis failed") from exc

        return Response(
            content=audio_bytes,
            status_code=200,
            media_type=content_type,
            headers={
                "X-TTS-Routed-Lang": lang,
                "X-TTS-Routed-Backend": "piper-local",
                "X-TTS-Routed-Model": target_model,
                "X-TTS-Routed-Voice": target_voice,
            },
        )

    upstream_payload = {
        "model": target_model,
        "input": text,
        "voice": target_voice,
        "response_format": payload.response_format,
        "speed": payload.speed,
    }

    client: httpx.AsyncClient | None = getattr(app.state, "http_client", None)
    try:
        if client is not None:
            resp = await client.post(
                f"{SPEACHES_BASE_URL}/v1/audio/speech",
                json=upstream_payload,
            )
        else:
            async with httpx.AsyncClient(timeout=120.0, trust_env=False) as tmp_client:
                resp = await tmp_client.post(
                    f"{SPEACHES_BASE_URL}/v1/audio/speech",
                    json=upstream_payload,
                )
    except httpx.TimeoutException as exc:
        logger.warning("Speaches TTS request timed out: %s", exc)
        raise HTTPException(status_code=504, detail="Upstream Speaches TTS timed out") from exc
    except httpx.RequestError as exc:
        logger.warning("Speaches TTS request failed: %s", exc)
        raise HTTPException(status_code=502, detail="Upstream Speaches TTS unavailable") from exc

    if resp.status_code >= 400:
        logger.warning("Speaches TTS returned HTTP %s: %s", resp.status_code, resp.text[:300])
        raise HTTPException(status_code=resp.status_code, detail=f"Upstream Speaches TTS returned HTTP {resp.status_code}")

    return Response(
        content=resp.content,
        status_code=resp.status_code,
        media_type=resp.headers.get("content-type", "audio/mpeg"),
        headers={
            "X-TTS-Routed-Lang": lang,
            "X-TTS-Routed-Backend": "speaches",
            "X-TTS-Routed-Model": target_model,
            "X-TTS-Routed-Voice": target_voice,
        },
    )
