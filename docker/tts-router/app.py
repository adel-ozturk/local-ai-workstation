from contextlib import asynccontextmanager
import asyncio
from collections import OrderedDict
import gc
import io
import os
import re
import subprocess
import threading
import wave
from pathlib import Path
from typing import Any

import httpx
from fastapi import FastAPI, HTTPException, Request, Response

try:
    from piper_tts import PiperVoice, SynthesisConfig
except ImportError:
    try:
        from piper import PiperVoice, SynthesisConfig
    except ImportError:
        PiperVoice = None  # type: ignore[assignment]
        SynthesisConfig = None  # type: ignore[assignment]

SPEACHES_BASE_URL = os.environ.get("SPEACHES_BASE_URL", "http://speaches:8000").rstrip("/")
MODELS_DIR = Path(os.environ.get("PIPER_MODELS_DIR", "/models"))
MAX_CACHED_PIPER_VOICES = int(os.environ.get("MAX_CACHED_PIPER_VOICES", "4"))

EN_MODEL = os.environ.get("TTS_EN_MODEL", "speaches-ai/Kokoro-82M-v1.0-ONNX")

# Local Piper models (0 MiB VRAM, ultra-fast CPU ONNX)
PIPER_VOICES: dict[str, tuple[str, str]] = {
    "lila": ("de_DE-lila_hokuspokus-high.onnx", "de"),
    "ramona": ("de_DE-ramona-low.onnx", "de"),
    "thorsten": ("de_DE-thorsten-high.onnx", "de"),
    "amy": ("en_US-amy-medium.onnx", "en"),
    "antalia": ("tr_TR-antalia-medium.onnx", "tr"),
    "fettah": ("tr_TR-fettah-medium.onnx", "tr"),
}

# Speaches Kokoro English voices (female & male)
KOKORO_VOICES = {
    "af_heart", "af_bella", "af_nova", "af_sarah", "af_sky", "af_alloy", "af_nicole",
    "bf_emma", "bf_alice", "bf_isabella", "bf_lily",
    "am_adam", "am_michael", "am_echo", "am_eric", "am_liam", "am_onyx", "am_fenrir",
    "bm_george", "bm_daniel", "bm_lewis", "bm_fable",
}

# Voices exposed in Open WebUI's dropdown (/v1/audio/voices)
CATALOG_VOICES: list[dict[str, str]] = [
    {"id": "auto", "name": "Auto Weiblich – Ultra-Schnell (DE Ramona / EN Amy / TR Antalia)"},
    {"id": "auto_hq", "name": "Auto Weiblich – High Quality (DE Lila / EN Heart / TR Antalia)"},
    {"id": "auto_male", "name": "Auto Männlich (DE Thorsten / EN Adam / TR Fettah)"},
    {"id": "ramona", "name": "Deutsch – Ramona (Weiblich, Ultra-Schnell)"},
    {"id": "lila", "name": "Deutsch – Lila (Weiblich, High Quality)"},
    {"id": "thorsten", "name": "Deutsch – Thorsten (Männlich, High)"},
    {"id": "amy", "name": "Englisch – Amy (Weiblich, US, Ultra-Schnell)"},
    {"id": "antalia", "name": "Türkisch – Antalia (Weiblich, Medium)"},
    {"id": "fettah", "name": "Türkisch – Fettah (Männlich, Medium)"},
    {"id": "af_heart", "name": "Englisch – Heart (Weiblich, US, Kokoro HQ)"},
    {"id": "af_bella", "name": "Englisch – Bella (Weiblich, US, Kokoro)"},
    {"id": "af_nova", "name": "Englisch – Nova (Weiblich, US, Kokoro)"},
    {"id": "af_sarah", "name": "Englisch – Sarah (Weiblich, US, Kokoro)"},
    {"id": "bf_emma", "name": "Englisch – Emma (Weiblich, UK, Kokoro)"},
    {"id": "am_adam", "name": "Englisch – Adam (Männlich, US, Kokoro)"},
    {"id": "am_michael", "name": "Englisch – Michael (Männlich, US, Kokoro)"},
    {"id": "bm_george", "name": "Englisch – George (Männlich, UK, Kokoro)"},
]

# Unambiguous language-specific characters
DE_UNIQUE_RE = re.compile(r"[äÄß]")
TR_UNIQUE_RE = re.compile(r"[ğĞşŞıİ]")
TR_SOFT_RE = re.compile(r"[çÇ]")
SHARED_DE_TR_RE = re.compile(r"[öÖüÜ]")
WORD_RE = re.compile(r"[a-zA-ZäöüßÄÖÜçğıİöşüÇĞÖŞÜ]+")

DE_WORDS = {
    "der", "die", "das", "und", "ist", "nicht", "ich", "ein", "eine", "einen",
    "einem", "einer", "mit", "fuer", "für", "auf", "den", "dem", "des", "von",
    "zu", "im", "als", "auch", "es", "an", "werden", "aus", "er", "hat",
    "dass", "sie", "nach", "wird", "bei", "um", "sind", "noch", "wie",
    "zum", "zur", "kann", "aber", "vor", "bis", "mehr", "durch", "man", "sein",
    "wurde", "wir", "du", "dir", "dich", "euch", "hier", "bitte", "danke",
    "hallo", "oder", "wenn", "weil", "dann", "doch", "schon", "sehr", "gut",
    "ja", "nein", "welche", "dieser", "diese", "dieses", "gibt", "habe", "haben",
    "machen", "soll", "sollte", "bild", "sprache", "datei", "keine", "kein",
    "immer", "wieder", "jetzt", "heute", "warum", "morgen", "guten", "abend",
    "stimme", "fragen", "hilfe", "können", "möchte", "würde", "über", "schön",
    "bin", "bist", "seid", "mein", "meine", "dein", "deine", "ihr", "ihre",
}

EN_WORDS = {
    "the", "and", "is", "are", "am", "was", "were", "have", "has", "had", "that",
    "this", "with", "for", "you", "your", "from", "they", "them", "their", "will",
    "would", "could", "should", "can", "not", "but", "what", "when", "where",
    "which", "who", "how", "there", "here", "about", "into", "than", "then",
    "also", "just", "only", "some", "more", "very", "please", "hello", "hi",
    "hey", "thanks", "thank", "yes", "no", "because", "while", "between",
    "through", "using", "code", "file", "image", "model", "does", "did", "been",
    "being", "its", "it", "our", "out", "over", "under", "again", "any", "good",
    "morning", "evening", "voice", "help", "today", "tomorrow", "want", "like",
    "i", "my", "me", "we", "us", "he", "she", "him", "her", "to", "of", "at",
    "on", "be", "do", "if", "or", "by", "as", "sure", "great", "welcome", "sorry",
    "now", "all", "one", "two", "know", "think", "make", "get", "see", "time",
}

TR_WORDS = {
    "bir", "ve", "bu", "için", "icin", "ile", "ben", "sen", "biz", "siz", "onlar",
    "nasıl", "nasil", "nasılsın", "nasilsin", "merhaba", "selam", "teşekkür",
    "tesekkur", "teşekkürler", "tesekkurler", "sağol", "sagol", "evet", "hayır",
    "hayir", "ne", "var", "yok", "gibi", "daha", "çok", "cok", "ama", "fakat",
    "değil", "degil", "olarak", "olan", "sonra", "önce", "once", "kadar", "şimdi",
    "simdi", "burada", "orada", "lütfen", "lutfen", "tamam", "güzel", "guzel",
    "büyük", "buyuk", "küçük", "kucuk", "neden", "niye", "nerede", "kim", "hangi",
    "seni", "beni", "bana", "sana", "bize", "size", "olur", "oldu", "olsun", "yap",
    "yapmak", "istiyorum", "yardım", "yardim", "günaydın", "gunaydin", "iyi",
    "akşamlar", "aksamlar", "geceler", "günler", "gunler", "hoş", "hos", "geldin",
    "geldiniz", "görüşürüz", "gorusuruz", "türkçe", "turkce", "almanca", "ingilizce",
    "konuş", "konus", "anlat", "söyle", "soyle", "mı", "mi", "mu", "mü", "da", "de",
    "veya", "ya", "hem", "her", "hiç", "hic", "şey", "sey", "zaman", "bugün", "bugun",
    "yarın", "yarin", "dün", "dun", "evde", "iş", "ses", "kadın", "kadin", "dil",
    "harika", "mükemmel", "mukemmel", "tabii", "elbette", "anlıyorum", "anliyorum",
}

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
_VOICE_LOCK = threading.Lock()


def _preload_default_voices() -> None:
    """Warm primary DE/EN/TR Piper voices on startup to eliminate cold-start voice latency."""
    for key in ("ramona", "amy", "antalia"):
        model_file, _ = PIPER_VOICES[key]
        if (MODELS_DIR / model_file).is_file():
            try:
                _get_piper_voice(model_file)
            except Exception:
                pass


@asynccontextmanager
async def _lifespan(_app: FastAPI):
    threading.Thread(target=_preload_default_voices, daemon=True).start()
    yield


app = FastAPI(title="Local DE/EN/TR Multi-Voice TTS Router", lifespan=_lifespan)


def detect_language(text: str) -> str:
    de_score = float(len(DE_UNIQUE_RE.findall(text)) * 4)
    tr_score = float(len(TR_UNIQUE_RE.findall(text)) * 4 + len(TR_SOFT_RE.findall(text)) * 2)
    en_score = 0.0

    shared_hits = len(SHARED_DE_TR_RE.findall(text))
    if shared_hits:
        de_score += shared_hits * 0.5
        tr_score += shared_hits * 0.5

    for w in WORD_RE.findall(text):
        norm = w.lower().replace("\u0307", "")
        if norm in DE_WORDS:
            de_score += 1.0
        if norm in EN_WORDS:
            en_score += 1.0
        if norm in TR_WORDS:
            tr_score += 1.0

    if tr_score > de_score and tr_score > en_score:
        return "tr"
    if en_score > de_score and en_score >= tr_score:
        return "en"
    return "de"


def resolve_target(requested_voice: str, text: str) -> tuple[str, str, str, str]:
    key = (requested_voice or "auto").strip().lower()
    key = VOICE_ALIASES.get(key, key)

    if key in PIPER_VOICES:
        model_file, lang = PIPER_VOICES[key]
        return ("piper", model_file, key, lang)

    if key in KOKORO_VOICES:
        return ("speaches", EN_MODEL, key, "en")

    lang = detect_language(text)
    if key == "auto_male":
        if lang == "tr":
            return ("piper", PIPER_VOICES["fettah"][0], "fettah", "tr")
        if lang == "en":
            return ("speaches", EN_MODEL, "am_adam", "en")
        return ("piper", PIPER_VOICES["thorsten"][0], "thorsten", "de")

    if key == "auto_hq":
        if lang == "tr":
            return ("piper", PIPER_VOICES["antalia"][0], "antalia", "tr")
        if lang == "en":
            return ("speaches", EN_MODEL, "af_heart", "en")
        return ("piper", PIPER_VOICES["lila"][0], "lila", "de")

    # Default: auto (female, ultra-fast local Piper ONNX for DE/EN/TR)
    if lang == "tr":
        return ("piper", PIPER_VOICES["antalia"][0], "antalia", "tr")
    if lang == "en":
        if (MODELS_DIR / PIPER_VOICES["amy"][0]).is_file():
            return ("piper", PIPER_VOICES["amy"][0], "amy", "en")
        return ("speaches", EN_MODEL, "af_heart", "en")
    if (MODELS_DIR / PIPER_VOICES["ramona"][0]).is_file():
        return ("piper", PIPER_VOICES["ramona"][0], "ramona", "de")
    return ("piper", PIPER_VOICES["lila"][0], "lila", "de")


def _get_piper_voice(model_file: str) -> Any:
    if PiperVoice is None:
        raise RuntimeError("piper-tts is not installed in this container")
    with _VOICE_LOCK:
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

    proc = subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", "pipe:0", *ffmpeg_args[fmt], "pipe:1"],
        input=wav_bytes,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout:
        raise RuntimeError(f"ffmpeg encoding to {fmt} failed: {proc.stderr.decode('utf-8', 'ignore')[:300]}")
    return proc.stdout, FORMAT_MIME[fmt]


def _synthesize_piper_sync(model_file: str, text: str, speed: float, response_format: str) -> tuple[bytes, str]:
    voice = _get_piper_voice(model_file)
    clamped_speed = max(0.5, min(2.0, float(speed or 1.0)))

    base_length_scale = 1.0
    cfg = getattr(voice, "config", None)
    if cfg is not None and getattr(cfg, "length_scale", None):
        base_length_scale = float(cfg.length_scale)
    length_scale = base_length_scale / clamped_speed

    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav_file:
        if hasattr(voice, "synthesize_wav"):
            if SynthesisConfig is not None:
                syn_cfg = SynthesisConfig(length_scale=length_scale)
                voice.synthesize_wav(text, wav_file, syn_config=syn_cfg)
            else:
                voice.synthesize_wav(text, wav_file)
        else:
            voice.synthesize(text, wav_file, length_scale=length_scale)

    return _encode_wav_bytes(buf.getvalue(), response_format)


@app.get("/health")
async def health() -> dict[str, Any]:
    return {
        "status": "ok",
        "languages": ["de", "en", "tr"],
        "voices": [v["id"] for v in CATALOG_VOICES],
    }


@app.get("/v1/models")
async def list_models() -> dict[str, Any]:
    return {
        "object": "list",
        "data": [
            {"id": "auto-de-en-tr", "object": "model", "owned_by": "local"},
            {"id": "auto-de-en", "object": "model", "owned_by": "local"},
            {"id": EN_MODEL, "object": "model", "owned_by": "speaches-ai"},
        ],
    }


@app.get("/v1/audio/voices")
async def list_voices() -> dict[str, Any]:
    return {"voices": CATALOG_VOICES}


@app.post("/v1/audio/speech")
async def synthesize(request: Request) -> Response:
    payload = await request.json()
    text = str(payload.get("input", "")).strip()
    if not text:
        raise HTTPException(status_code=400, detail="Missing 'input' text")

    req_voice = str(payload.get("voice", "auto"))
    response_format = str(payload.get("response_format", "mp3"))
    speed = float(payload.get("speed", 1.0))

    backend, target_model, target_voice, lang = resolve_target(req_voice, text)

    if backend == "piper":
        try:
            audio_bytes, content_type = await asyncio.to_thread(
                _synthesize_piper_sync, target_model, text, speed, response_format
            )
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"Piper synthesis error: {exc}") from exc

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
        "response_format": response_format,
        "speed": speed,
    }

    async with httpx.AsyncClient(timeout=120.0) as client:
        resp = await client.post(
            f"{SPEACHES_BASE_URL}/v1/audio/speech",
            json=upstream_payload,
        )

    if resp.status_code >= 400:
        raise HTTPException(status_code=resp.status_code, detail=resp.text[:500])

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
