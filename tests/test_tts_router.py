import concurrent.futures
import threading
import time
from pathlib import Path

import httpx
import pytest
from conftest import load_project_module
from fastapi.testclient import TestClient


@pytest.fixture
def tts_mod(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("PIPER_MODELS_DIR", str(tmp_path))
    mod = load_project_module("tts_router_app_test", "docker/tts-router/app.py")
    mod.MODELS_DIR = tmp_path
    mod.reset_language_memory()
    return mod


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("Das ist eine schöne Übersicht mit Größe.", "de"),
        ("Hello, can you help me check this file today?", "en"),
        ("Merhaba, bugün nasılsın? Çok güzel görünüyor.", "tr"),
        ("Güzel günler", "tr"),
        ("Was machst du am Wochenende?", "de"),
        ("Ich will am Montag los.", "de"),
        ("Alles klar.", "de"),
        ("Absolutely!", "en"),
        ("Perfect.", "en"),
        ("Let's start.", "en"),
        ("Exactly.", "en"),
        ("Peki.", "tr"),
        ("Maalesef olmaz.", "tr"),
    ],
)
def test_detect_language(tts_mod, text: str, expected: str):
    tts_mod.reset_language_memory()
    assert tts_mod.detect_language(text) == expected


def test_detect_language_short_memory_and_ordered_fallback(tts_mod, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("VOICE_LANGUAGES", "en,de,tr")
    tts_mod.reset_language_memory()
    # Short text with no prior memory falls back to first language in VOICE_LANGUAGES
    assert tts_mod.detect_language("OK.") == "en"

    monkeypatch.setenv("VOICE_LANGUAGES", "de,en,tr")
    tts_mod.reset_language_memory()
    assert tts_mod.detect_language("OK.") == "de"

    # After a confident English sentence, "OK." stays English
    assert tts_mod.detect_language("Let's start with the first step.") == "en"
    assert tts_mod.detect_language("OK.") == "en"


def test_resolve_target_explicit_aliases_and_auto(tts_mod):
    assert tts_mod.resolve_target("ramona", "anything") == ("piper", "de_DE-ramona-low.onnx", "ramona", "de")
    assert tts_mod.resolve_target("de_male", "anything") == ("piper", "de_DE-thorsten-high.onnx", "thorsten", "de")
    assert tts_mod.resolve_target("af_heart", "anything")[0] == "speaches"
    assert tts_mod.resolve_target("auto_male", "This is an English sentence.")[2] == "am_adam"
    assert tts_mod.resolve_target("auto_hq", "Das ist ein deutscher Satz.")[2] == "lila"
    assert tts_mod.resolve_target("auto", "Merhaba dünya nasılsın?")[2] == "antalia"

    # When amy.onnx is absent, auto EN falls back to Kokoro via Speaches.
    assert tts_mod.resolve_target("auto", "Hello world, this is a test.")[0] == "speaches"

    # When amy.onnx exists locally, auto EN routes to Piper.
    (tts_mod.MODELS_DIR / "en_US-amy-medium.onnx").write_bytes(b"stub")
    assert tts_mod.resolve_target("auto", "Hello world, this is a test.")[2] == "amy"


def test_endpoints_and_validation(tts_mod, monkeypatch: pytest.MonkeyPatch):
    client = TestClient(tts_mod.app)

    assert client.get("/health").json()["status"] == "ok"
    assert len(client.get("/v1/audio/voices").json()["voices"]) == 17
    assert len(client.get("/v1/models").json()["data"]) == 4

    blank = client.post("/v1/audio/speech", json={"input": "   "})
    assert blank.status_code == 400

    bad_speed_low = client.post("/v1/audio/speech", json={"input": "Hello", "speed": 0.3})
    assert bad_speed_low.status_code == 422

    bad_speed_high = client.post("/v1/audio/speech", json={"input": "Hello", "speed": 3.0})
    assert bad_speed_high.status_code == 422

    too_long = client.post("/v1/audio/speech", json={"input": "x" * 10_001})
    assert too_long.status_code == 422

    bad_format = client.post("/v1/audio/speech", json={"input": "Hello", "response_format": "ogg"})
    assert bad_format.status_code == 422

    # Mocked Piper path.
    monkeypatch.setattr(tts_mod, "_synthesize_piper_sync", lambda *args: (b"FAKE_WAV", "audio/wav"))
    piper_resp = client.post(
        "/v1/audio/speech",
        json={"input": "Hallo Welt", "voice": "ramona", "response_format": "wav"},
    )
    assert piper_resp.status_code == 200
    assert piper_resp.content == b"FAKE_WAV"
    assert piper_resp.headers["x-tts-routed-backend"] == "piper-local"
    assert piper_resp.headers["x-tts-routed-voice"] == "ramona"

    # Piper error should not echo internal paths.
    def fail_piper(*args):
        raise RuntimeError("/secret/internal/path/model.onnx failed")

    monkeypatch.setattr(tts_mod, "_synthesize_piper_sync", fail_piper)
    err_resp = client.post("/v1/audio/speech", json={"input": "Hallo", "voice": "ramona"})
    assert err_resp.status_code == 500
    assert "/secret/internal" not in err_resp.text

    # Mocked Speaches forwarding path.
    class FakeAsyncClient:
        async def post(self, url, json):
            return httpx.Response(
                200,
                content=b"FAKE_MP3",
                headers={"content-type": "audio/mpeg"},
            )

    tts_mod.app.state.http_client = FakeAsyncClient()
    sp_resp = client.post(
        "/v1/audio/speech",
        json={"input": "Hello there", "voice": "af_heart", "response_format": "mp3"},
    )
    assert sp_resp.status_code == 200
    assert sp_resp.content == b"FAKE_MP3"
    assert sp_resp.headers["x-tts-routed-backend"] == "speaches"
    assert sp_resp.headers["x-tts-routed-voice"] == "af_heart"

    # Upstream network errors map to 502 / 504 cleanly.
    class ConnectFailClient:
        async def post(self, url, json):
            raise httpx.ConnectError("connection refused")

    tts_mod.app.state.http_client = ConnectFailClient()
    assert client.post("/v1/audio/speech", json={"input": "Hello", "voice": "af_heart"}).status_code == 502

    class TimeoutClient:
        async def post(self, url, json):
            raise httpx.ReadTimeout("timed out")

    tts_mod.app.state.http_client = TimeoutClient()
    assert client.post("/v1/audio/speech", json={"input": "Hello", "voice": "af_heart"}).status_code == 504

    class UpstreamErrorClient:
        async def post(self, url, json):
            return httpx.Response(500, text="internal traceback /home/ubuntu/secret")

    tts_mod.app.state.http_client = UpstreamErrorClient()
    up_err = client.post("/v1/audio/speech", json={"input": "Hello", "voice": "af_heart"})
    assert up_err.status_code == 500
    assert "/home/ubuntu/secret" not in up_err.text


def test_synthesize_piper_sync_serializes_concurrent_calls(tts_mod, monkeypatch: pytest.MonkeyPatch):
    active = 0
    max_concurrent = 0
    counter_lock = threading.Lock()

    class SlowFakeVoice:
        config = None

        def synthesize_wav(self, text, wav_file, **kwargs):
            nonlocal active, max_concurrent
            with counter_lock:
                active += 1
                max_concurrent = max(max_concurrent, active)
            time.sleep(0.05)
            wav_file.setnchannels(1)
            wav_file.setsampwidth(2)
            wav_file.setframerate(22050)
            wav_file.writeframes(b"\x00\x00" * 10)
            with counter_lock:
                active -= 1

    monkeypatch.setattr(tts_mod, "_get_piper_voice", lambda _model: SlowFakeVoice())
    monkeypatch.setattr(tts_mod, "_encode_wav_bytes", lambda wav_bytes, fmt: (wav_bytes, "audio/wav"))

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futs = [
            pool.submit(tts_mod._synthesize_piper_sync, "ramona.onnx", "one", 1.0, "wav"),
            pool.submit(tts_mod._synthesize_piper_sync, "ramona.onnx", "two", 1.0, "wav"),
        ]
        results = [f.result() for f in futs]

    assert len(results) == 2
    assert max_concurrent == 1


def test_filter_available_voices_and_custom_voices_json(tts_mod, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("TTS_FILTER_AVAILABLE_VOICES", "true")
    monkeypatch.setenv("VOICE_LANGUAGES", "en,es")

    # Only English Piper voice + custom Spanish voice exist in MODELS_DIR.
    (tts_mod.MODELS_DIR / "en_US-amy-medium.onnx").write_bytes(b"stub")
    (tts_mod.MODELS_DIR / "es_ES-davefx-medium.onnx").write_bytes(b"stub")
    (tts_mod.MODELS_DIR / "voices.json").write_text(
        '{"davefx": {"file": "es_ES-davefx-medium.onnx", "lang": "es", "name": "Spanish - DaveFX"}}',
        encoding="utf-8",
    )

    client = TestClient(tts_mod.app)
    voice_ids = [v["id"] for v in client.get("/v1/audio/voices").json()["voices"]]
    assert "amy" in voice_ids
    assert "davefx" in voice_ids
    assert "af_heart" in voice_ids
    assert "ramona" not in voice_ids
    assert "antalia" not in voice_ids

    assert tts_mod.resolve_target("davefx", "Hola mundo") == ("piper", "es_ES-davefx-medium.onnx", "davefx", "es")


def test_single_language_tie_break_and_kokoro_gating(tts_mod, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("TTS_FILTER_AVAILABLE_VOICES", "true")
    monkeypatch.setenv("VOICE_LANGUAGES", "en")
    assert tts_mod.detect_language("Okay") == "en"

    monkeypatch.setenv("VOICE_LANGUAGES", "de")
    (tts_mod.MODELS_DIR / "de_DE-ramona-low.onnx").write_bytes(b"stub")
    backend, _, voice, lang = tts_mod.resolve_target("auto", "Hello world")
    assert backend == "piper"
    assert voice == "ramona"
    assert lang == "de"

    # Non-DE/EN/TR single-language install (French only) must route "auto" to siwis instead of missing ramona.
    monkeypatch.setenv("VOICE_LANGUAGES", "fr")
    (tts_mod.MODELS_DIR / "fr_FR-siwis-medium.onnx").write_bytes(b"stub")
    (tts_mod.MODELS_DIR / "voices.json").write_text(
        '{"siwis": {"file": "fr_FR-siwis-medium.onnx", "lang": "fr", "name": "French - Siwis"}}',
        encoding="utf-8",
    )
    assert tts_mod.resolve_target("auto", "Bonjour tout le monde") == ("piper", "fr_FR-siwis-medium.onnx", "siwis", "fr")
    assert tts_mod.resolve_target("auto_hq", "Bonjour tout le monde") == ("piper", "fr_FR-siwis-medium.onnx", "siwis", "fr")
    assert tts_mod.resolve_target("auto_male", "Bonjour tout le monde") == ("piper", "fr_FR-siwis-medium.onnx", "siwis", "fr")
    # Single installed voice hides redundant auto* entries
    visible_ids = [v["id"] for v in tts_mod._visible_catalog_voices()]
    assert visible_ids == ["siwis"]


def test_has_piper_model_does_not_cache_missing_forever(tts_mod, monkeypatch, tmp_path):
    monkeypatch.setattr(tts_mod, "MODELS_DIR", tmp_path)
    assert tts_mod._has_piper_model("es_ES-davefx-medium.onnx") is False
    (tmp_path / "es_ES-davefx-medium.onnx").write_bytes(b"onnx")
    assert tts_mod._has_piper_model("es_ES-davefx-medium.onnx") is True


def test_bilingual_en_fr_routes_french_to_siwis_not_english(tts_mod, monkeypatch, tmp_path):
    monkeypatch.setattr(tts_mod, "MODELS_DIR", tmp_path)
    monkeypatch.setenv("TTS_FILTER_AVAILABLE_VOICES", "true")
    monkeypatch.setenv("VOICE_LANGUAGES", "en,fr")
    (tmp_path / "en_US-amy-medium.onnx").write_bytes(b"stub")
    (tmp_path / "fr_FR-siwis-medium.onnx").write_bytes(b"stub")
    (tmp_path / "voices.json").write_text(
        '{"siwis": {"file": "fr_FR-siwis-medium.onnx", "lang": "fr", "name": "French - Siwis"}}',
        encoding="utf-8",
    )
    assert tts_mod.detect_language("Bonjour, comment allez-vous ?") == "fr"
    assert tts_mod.resolve_target("auto", "Bonjour, comment allez-vous ?") == (
        "piper",
        "fr_FR-siwis-medium.onnx",
        "siwis",
        "fr",
    )
    assert tts_mod.resolve_target("auto", "The quick brown fox jumps over the lazy dog") == (
        "piper",
        "en_US-amy-medium.onnx",
        "amy",
        "en",
    )


def test_accented_unicode_words_and_disabled_lang_isolation(tts_mod, monkeypatch: pytest.MonkeyPatch, tmp_path: Path):
    monkeypatch.setattr(tts_mod, "MODELS_DIR", tmp_path)
    monkeypatch.setenv("TTS_FILTER_AVAILABLE_VOICES", "true")
    monkeypatch.setenv("VOICE_LANGUAGES", "de,pl")
    assert tts_mod.detect_language("Cześć, dziękuję") == "pl"

    # Disabled TR must not hijack French 'de' word inside VOICE_LANGUAGES=en,fr
    monkeypatch.setenv("VOICE_LANGUAGES", "en,fr")
    (tmp_path / "en_US-amy-medium.onnx").write_bytes(b"stub")
    (tmp_path / "fr_FR-siwis-medium.onnx").write_bytes(b"stub")
    (tmp_path / "voices.json").write_text(
        '{"siwis": {"file": "fr_FR-siwis-medium.onnx", "lang": "fr", "name": "French - Siwis"}}',
        encoding="utf-8",
    )
    tts_mod._EXTRA_VOICES_CACHE = (None, {}, [])
    assert tts_mod.detect_language("Je viens de Lyon et de Nice") == "fr"
    assert tts_mod.resolve_target("auto", "Je viens de Lyon et de Nice")[2] == "siwis"


def test_load_extra_voices_mtime_cache_invalidation(tts_mod, monkeypatch: pytest.MonkeyPatch, tmp_path: Path):
    monkeypatch.setattr(tts_mod, "MODELS_DIR", tmp_path)
    tts_mod._EXTRA_VOICES_CACHE = (None, {}, [])
    assert tts_mod._load_extra_voices() == ({}, [])

    sidecar = tmp_path / "voices.json"
    sidecar.write_text(
        '{"siwis": {"file": "fr_FR-siwis-medium.onnx", "lang": "fr", "name": "French - Siwis"}}',
        encoding="utf-8",
    )
    ep1, _ = tts_mod._load_extra_voices()
    assert "siwis" in ep1

    # Update file with different size -> cache refreshes automatically
    sidecar.write_text(
        '{"davefx": {"file": "es_ES-davefx-medium.onnx", "lang": "es", "name": "Spanish - DaveFX"}}',
        encoding="utf-8",
    )
    ep2, _ = tts_mod._load_extra_voices()
    assert "davefx" in ep2 and "siwis" not in ep2


def test_deleted_piper_model_is_detected_immediately(tts_mod, monkeypatch: pytest.MonkeyPatch, tmp_path: Path):
    monkeypatch.setattr(tts_mod, "MODELS_DIR", tmp_path)
    monkeypatch.setenv("TTS_FILTER_AVAILABLE_VOICES", "true")
    monkeypatch.setenv("VOICE_LANGUAGES", "en")
    amy_file = tmp_path / "en_US-amy-medium.onnx"
    amy_file.write_bytes(b"stub")
    assert tts_mod._has_piper_model("en_US-amy-medium.onnx") is True
    assert tts_mod.resolve_target("auto", "Hello world")[0] == "piper"

    # Deleting the file must take effect immediately without stale cache
    amy_file.unlink()
    assert tts_mod._has_piper_model("en_US-amy-medium.onnx") is False
    assert tts_mod.resolve_target("auto", "Hello world")[0] == "speaches"
