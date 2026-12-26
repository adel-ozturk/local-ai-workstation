import asyncio
import gc
import io
import json
import logging
import os
import re
import subprocess
import threading
import wave
from collections import OrderedDict
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Literal

import httpx
from fastapi import FastAPI, HTTPException, Response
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

# Unambiguous language-specific characters.
DE_UNIQUE_RE = re.compile(r"[äÄß]")
TR_UNIQUE_RE = re.compile(r"[ğĞşŞıİ]")
TR_SOFT_RE = re.compile(r"[çÇ]")
SHARED_DE_TR_RE = re.compile(r"[öÖüÜ]")
WORD_RE = re.compile(r"[a-zA-ZäöüßÄÖÜçğıİşÇĞŞ]+")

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
_SYNTH_LOCK = threading.Lock()
_MODEL_PRESENCE_CACHE: dict[tuple[Path, str], bool] = {}


def _filter_available_enabled() -> bool:
    return os.environ.get("TTS_FILTER_AVAILABLE_VOICES", "false").strip().lower() in ("1", "true", "yes")


def _enabled_voice_languages() -> set[str]:
    raw = os.environ.get("VOICE_LANGUAGES", "de,en,tr")
    langs = {item.strip().lower() for item in raw.split(",") if item.strip()}
    return langs or {"de", "en", "tr"}


def _load_extra_voices() -> tuple[dict[str, tuple[str, str]], list[dict[str, str]]]:
    """Load optional custom Piper voices from MODELS_DIR/voices.json."""
    sidecar = MODELS_DIR / "voices.json"
    if not sidecar.is_file():
        return {}, []
    try:
        raw = json.loads(sidecar.read_text(encoding="utf-8"))
    except Exception as exc:
        logger.warning("Failed to parse %s: %s", sidecar, exc)
        return {}, []
    if not isinstance(raw, dict):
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
    enabled_langs: set[str],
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
    threading.Thread(target=_preload_default_voices, daemon=True).start()
    try:
        yield
    finally:
        await client.aclose()


app = FastAPI(title="Local Multi-Voice TTS Router", lifespan=_lifespan)

EXTRA_LANG_WORDS: dict[str, set[str]] = {
    "fr": {"bonjour", "merci", "comment", "vous", "avec", "pour", "dans", "les", "des", "une", "est", "sont", "tout", "monde", "oui", "non", "très", "bien", "allez"},
    "es": {"hola", "gracias", "como", "cómo", "está", "para", "con", "los", "las", "una", "por", "que", "qué", "pero", "todo", "mundo", "bien", "buenos", "días"},
    "it": {"ciao", "grazie", "come", "stai", "con", "per", "gli", "una", "che", "sono", "tutto", "mondo", "buongiorno", "molto", "bene"},
    "pl": {"cześć", "dziękuję", "jak", "się", "jest", "nie", "tak", "dla", "oraz", "wszystko", "bardzo", "dobrze", "dzień", "dobry"},
    "nl": {"hallo", "bedankt", "hoe", "gaat", "het", "met", "een", "van", "voor", "zijn", "niet", "goed", "wereld", "dank"},
    "pt": {"olá", "obrigado", "obrigada", "como", "está", "para", "com", "uma", "que", "tudo", "mundo", "bom", "dia", "muito", "bem"},
}


def detect_language(text: str) -> str:
    enabled = _enabled_voice_languages()
    de_score = float(len(DE_UNIQUE_RE.findall(text)) * 4)
    tr_score = float(len(TR_UNIQUE_RE.findall(text)) * 4 + len(TR_SOFT_RE.findall(text)) * 2)
    en_score = 0.0
    extra_scores: dict[str, float] = {k: 0.0 for k in EXTRA_LANG_WORDS if k in enabled}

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
        for code in extra_scores:
            if norm in EXTRA_LANG_WORDS[code]:
                extra_scores[code] += 1.0

    best_extra_lang = ""
    best_extra_score = 0.0
    for code, sc in extra_scores.items():
        if sc > best_extra_score:
            best_extra_lang = code
            best_extra_score = sc

    if best_extra_score > 0 and best_extra_score >= max(de_score, en_score, tr_score):
        return best_extra_lang
    if tr_score > de_score and tr_score > en_score:
        return "tr"
    if en_score > de_score and en_score >= tr_score:
        return "en"
    if de_score > 0:
        return "de"
    if len(enabled) == 1:
        return next(iter(enabled))
    if "de" not in enabled:
        non_en = sorted(lang for lang in enabled if lang != "en")
        if non_en:
            return non_en[0]
        if enabled:
            return sorted(enabled)[0]
    return "de"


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
    en_allowed = ("en" in enabled_langs) or not _filter_available_enabled()
    if len(enabled_langs) == 1 and _filter_available_enabled():
        lang = next(iter(enabled_langs))

    if key == "auto_male":
        if lang not in ("de", "en", "tr"):
            fallback = _first_installed_piper(all_piper, lang, enabled_langs)
            if fallback is not None:
                return fallback
        if lang == "tr":
            if _has_piper_model(all_piper["fettah"][0]) or not _filter_available_enabled():
                return ("piper", all_piper["fettah"][0], "fettah", "tr")
            if _has_piper_model(all_piper["antalia"][0]):
                return ("piper", all_piper["antalia"][0], "antalia", "tr")
        if lang == "en" and en_allowed:
            return ("speaches", EN_MODEL, "am_adam", "en")
        if _has_piper_model(all_piper["thorsten"][0]) or not _filter_available_enabled():
            return ("piper", all_piper["thorsten"][0], "thorsten", "de")
        if en_allowed:
            return ("speaches", EN_MODEL, "am_adam", "en")
        if _has_piper_model(all_piper["ramona"][0]):
            return ("piper", all_piper["ramona"][0], "ramona", "de")
        fallback = _first_installed_piper(all_piper, lang, enabled_langs)
        if fallback is not None:
            return fallback
        return ("piper", all_piper["thorsten"][0], "thorsten", "de")

    if key == "auto_hq":
        if lang not in ("de", "en", "tr"):
            fallback = _first_installed_piper(all_piper, lang, enabled_langs)
            if fallback is not None:
                return fallback
        if lang == "tr":
            if _has_piper_model(all_piper["antalia"][0]) or not _filter_available_enabled():
                return ("piper", all_piper["antalia"][0], "antalia", "tr")
        if lang == "en" and en_allowed:
            return ("speaches", EN_MODEL, "af_heart", "en")
        if _has_piper_model(all_piper["lila"][0]) or not _filter_available_enabled():
            return ("piper", all_piper["lila"][0], "lila", "de")
        if en_allowed:
            return ("speaches", EN_MODEL, "af_heart", "en")
        if _has_piper_model(all_piper["ramona"][0]):
            return ("piper", all_piper["ramona"][0], "ramona", "de")
        fallback = _first_installed_piper(all_piper, lang, enabled_langs)
        if fallback is not None:
            return fallback
        return ("piper", all_piper["lila"][0], "lila", "de")

    # Default: auto (female, fast local Piper ONNX for DE/EN/TR, or any installed voice for custom languages).
    if lang not in ("de", "en", "tr"):
        fallback = _first_installed_piper(all_piper, lang, enabled_langs)
        if fallback is not None:
            return fallback
    if lang == "tr":
        if _has_piper_model(all_piper["antalia"][0]) or not _filter_available_enabled():
            return ("piper", all_piper["antalia"][0], "antalia", "tr")
    if lang == "en" and en_allowed:
        if _has_piper_model(all_piper["amy"][0]):
            return ("piper", all_piper["amy"][0], "amy", "en")
        return ("speaches", EN_MODEL, "af_heart", "en")
    if _has_piper_model(all_piper["ramona"][0]):
        return ("piper", all_piper["ramona"][0], "ramona", "de")
    if _has_piper_model(all_piper["lila"][0]) or not _filter_available_enabled():
        return ("piper", all_piper["lila"][0], "lila", "de")
    fallback = _first_installed_piper(all_piper, lang, enabled_langs)
    if fallback is not None:
        return fallback
    if en_allowed and _has_piper_model(all_piper["amy"][0]):
        return ("piper", all_piper["amy"][0], "amy", "en")
    if en_allowed:
        return ("speaches", EN_MODEL, "af_heart", "en")
    return ("piper", all_piper["ramona"][0], "ramona", "de")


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
