"""Language detection accuracy benchmark against pemistahl/lingua public testdata.

Test data credit: Peter M. Stahl, pemistahl/lingua (Apache-2.0),
commit 8aa23cd523c9e13464159e7f35571c1169c9ec94,
folder src/accuracyReport/resources/language-testdata.

Run explicitly with:
    RUN_VOICE_BENCHMARK=1 pytest -v tests/test_voice_benchmark.py
"""

from __future__ import annotations

import os

import httpx
import pytest
from conftest import load_project_module

LINGUA_COMMIT = "8aa23cd523c9e13464159e7f35571c1169c9ec94"
BASE_URL = (
    f"https://raw.githubusercontent.com/pemistahl/lingua/{LINGUA_COMMIT}"
    "/src/accuracyReport/resources/language-testdata"
)

THRESHOLDS = {
    "sentences": 0.99,
    "word-pairs": 0.95,
    "single-words": 0.88,
}


@pytest.mark.skipif(
    os.environ.get("RUN_VOICE_BENCHMARK", "").strip() not in ("1", "true", "yes"),
    reason="Set RUN_VOICE_BENCHMARK=1 to download lingua testdata and run accuracy benchmark",
)
def test_voice_language_detection_meets_lingua_thresholds(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("VOICE_LANGUAGES", "de,en,tr")
    mod = load_project_module("tts_router_benchmark", "docker/tts-router/app.py")

    with httpx.Client(timeout=30.0, follow_redirects=True) as client:
        for category, min_acc in THRESHOLDS.items():
            for lang in ("de", "en", "tr"):
                url = f"{BASE_URL}/{category}/{lang}.txt"
                resp = client.get(url)
                resp.raise_for_status()
                lines = [ln.strip() for ln in resp.text.splitlines() if ln.strip()]
                assert len(lines) >= 100
                correct = 0
                for line in lines:
                    mod.reset_language_memory()
                    if mod.detect_language(line) == lang:
                        correct += 1
                acc = correct / len(lines)
                print(f"[BENCH] {category}/{lang}: {acc * 100:.2f}% ({correct}/{len(lines)})")
                assert acc >= min_acc, f"{category}/{lang} accuracy {acc:.4f} < {min_acc:.2f}"
