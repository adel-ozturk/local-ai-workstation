import hashlib
import json
from pathlib import Path

from conftest import load_project_module


def test_update_and_check_catalog_with_mocked_upstream(tmp_path: Path):
    mod = load_project_module("update_catalog_hashes_test", "scripts/maintain/update_catalog_hashes.py")

    sample_json_bytes = b'{"sample": true}\n'
    sample_json_sha = hashlib.sha256(sample_json_bytes).hexdigest()
    lfs_sha = "a" * 64
    gh_sha = "b" * 64
    pinned_rev = "1" * 40

    class FakeResolver(mod.CatalogResolver):
        def __init__(self):
            self._hf_revisions = {}
            self._hf_trees = {}
            self._gh_releases = {}

        def get_hf_main_sha(self, repo: str) -> str:
            return pinned_rev

        def get_hf_tree_dir(self, repo: str, revision: str, parent_dir: str):
            return {
                "en/en_US/amy/medium/en_US-amy-medium.onnx": {
                    "path": "en/en_US/amy/medium/en_US-amy-medium.onnx",
                    "lfs": {"oid": lfs_sha, "size": 123456},
                },
                "en/en_US/amy/medium/en_US-amy-medium.onnx.json": {
                    "path": "en/en_US/amy/medium/en_US-amy-medium.onnx.json",
                },
            }

        def download_and_hash(self, url: str, headers=None):
            return len(sample_json_bytes), sample_json_sha

        def get_gh_release_assets(self, repo: str, tag: str):
            return {
                "llama-b13638-bin-win-cuda-12.4-x64.zip": {
                    "name": "llama-b13638-bin-win-cuda-12.4-x64.zip",
                    "size": 99999,
                    "digest": f"sha256:{gh_sha}",
                },
                "cudart-llama-bin-win-cuda-12.4-x64.zip": {
                    "name": "cudart-llama-bin-win-cuda-12.4-x64.zip",
                    "size": 55555,
                    "digest": f"sha256:{gh_sha}",
                },
            }

    catalog_v2 = {
        "schema_version": 2,
        "heavy_llm": {
            "cuda_12_4": {
                "bin_url": "https://github.com/ggml-org/llama.cpp/releases/download/b13638/llama-b13638-bin-win-cuda-12.4-x64.zip",
                "cudart_url": "https://github.com/ggml-org/llama.cpp/releases/download/b13638/cudart-llama-bin-win-cuda-12.4-x64.zip",
                "size_gb": 0.45,
            },
            "qwen4_35b_a3b": [],
        },
        "piper_voices": [
            {
                "id": "amy",
                "lang": "en",
                "source": "huggingface",
                "onnx_url": "https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US/amy/medium/en_US-amy-medium.onnx",
                "json_url": "https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US/amy/medium/en_US-amy-medium.onnx.json",
            }
        ],
        "comfyui_pipelines": {},
    }

    resolver = FakeResolver()
    updated = mod.update_catalog(catalog_v2, resolver)
    assert updated["schema_version"] == 3
    assert "/resolve/main/" not in json.dumps(updated)
    assert updated["piper_voices"][0]["onnx"]["sha256"] == lfs_sha
    assert updated["piper_voices"][0]["json"]["sha256"] == sample_json_sha
    assert updated["heavy_llm"]["cuda_12_4"]["bin"]["sha256"] == gh_sha
    assert mod.check_catalog(updated, resolver=resolver) == []

    # Simulate hash drift -> check_catalog reports error
    updated["piper_voices"][0]["onnx"]["sha256"] = "c" * 64
    errs = mod.check_catalog(updated, resolver=resolver)
    assert any("sha256 drift" in e for e in errs)
