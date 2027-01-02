"""Resolve and verify pinned revisions, byte sizes, and SHA-256 hashes in model-catalog.json.

Usage:
    python scripts/maintain/update_catalog_hashes.py            # update catalog to schema_version 3
    python scripts/maintain/update_catalog_hashes.py --check    # verify no drift (exits non-zero on error)
    python scripts/maintain/update_catalog_hashes.py --check --offline
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path
from typing import Any

import httpx

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CATALOG = REPO_ROOT / "skills" / "local-ai-workstation" / "references" / "model-catalog.json"

HF_URL_RE = re.compile(r"^https://huggingface\.co/([^/]+/[^/]+)/resolve/([^/]+)/(.+)$")
GH_RELEASE_URL_RE = re.compile(r"^https://github\.com/([^/]+/[^/]+)/releases/download/([^/]+)/(.+)$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


class CatalogResolver:
    def __init__(self, client: httpx.Client) -> None:
        self.client = client
        self._hf_revisions: dict[str, str] = {}
        self._hf_trees: dict[tuple[str, str], dict[str, dict[str, Any]]] = {}
        self._gh_releases: dict[tuple[str, str], dict[str, dict[str, Any]]] = {}

    def _hf_headers(self) -> dict[str, str]:
        tok = os.environ.get("HF_TOKEN", "").strip()
        return {"Authorization": f"Bearer {tok}"} if tok else {}

    def _gh_headers(self) -> dict[str, str]:
        headers = {"Accept": "application/vnd.github+json"}
        tok = os.environ.get("GITHUB_TOKEN", "").strip()
        if tok:
            headers["Authorization"] = f"Bearer {tok}"
        return headers

    def get_hf_main_sha(self, repo: str) -> str:
        if repo not in self._hf_revisions:
            resp = self.client.get(
                f"https://huggingface.co/api/models/{repo}/revision/main",
                headers=self._hf_headers(),
            )
            resp.raise_for_status()
            sha = resp.json()["sha"]
            self._hf_revisions[repo] = sha
        return self._hf_revisions[repo]

    def get_hf_tree_dir(self, repo: str, revision: str, parent_dir: str) -> dict[str, dict[str, Any]]:
        key = (repo, revision, parent_dir)
        if key not in self._hf_trees:
            url = (
                f"https://huggingface.co/api/models/{repo}/tree/{revision}/{parent_dir}"
                if parent_dir
                else f"https://huggingface.co/api/models/{repo}/tree/{revision}"
            )
            resp = self.client.get(url, headers=self._hf_headers())
            resp.raise_for_status()
            entries = resp.json()
            self._hf_trees[key] = {e["path"]: e for e in entries if isinstance(e, dict) and "path" in e}
        return self._hf_trees[key]

    def download_and_hash(self, url: str, headers: dict[str, str] | None = None) -> tuple[int, str]:
        hasher = hashlib.sha256()
        total = 0
        with self.client.stream("GET", url, headers=headers or {}, follow_redirects=True) as resp:
            resp.raise_for_status()
            for chunk in resp.iter_bytes(chunk_size=65536):
                hasher.update(chunk)
                total += len(chunk)
        return total, hasher.hexdigest()

    def resolve_hf_asset(self, url: str) -> dict[str, Any]:
        m = HF_URL_RE.match(url)
        if not m:
            raise ValueError(f"Not a Hugging Face resolve URL: {url}")
        repo, rev, file_path = m.group(1), m.group(2), m.group(3)
        pinned_rev = self.get_hf_main_sha(repo) if rev == "main" else rev
        parent_dir = file_path.rsplit("/", 1)[0] if "/" in file_path else ""
        tree = self.get_hf_tree_dir(repo, pinned_rev, parent_dir)
        if file_path not in tree:
            raise KeyError(f"{file_path} not found in Hugging Face tree {repo}@{pinned_rev}")
        entry = tree[file_path]
        pinned_url = f"https://huggingface.co/{repo}/resolve/{pinned_rev}/{file_path}"
        lfs = entry.get("lfs")
        if isinstance(lfs, dict) and lfs.get("oid") and lfs.get("size") is not None:
            size_bytes = int(lfs["size"])
            sha256 = str(lfs["oid"]).lower()
        else:
            size_bytes, sha256 = self.download_and_hash(pinned_url, headers=self._hf_headers())
        return {
            "url": pinned_url,
            "revision": pinned_rev,
            "size_bytes": size_bytes,
            "sha256": sha256,
        }

    def get_gh_release_assets(self, repo: str, tag: str) -> dict[str, dict[str, Any]]:
        key = (repo, tag)
        if key not in self._gh_releases:
            resp = self.client.get(
                f"https://api.github.com/repos/{repo}/releases/tags/{tag}",
                headers=self._gh_headers(),
            )
            resp.raise_for_status()
            assets = resp.json().get("assets", [])
            self._gh_releases[key] = {a["name"]: a for a in assets if isinstance(a, dict) and "name" in a}
        return self._gh_releases[key]

    def resolve_gh_asset(self, url: str) -> dict[str, Any]:
        m = GH_RELEASE_URL_RE.match(url)
        if not m:
            raise ValueError(f"Not a GitHub release URL: {url}")
        repo, tag, filename = m.group(1), m.group(2), m.group(3)
        assets = self.get_gh_release_assets(repo, tag)
        if filename not in assets:
            raise KeyError(f"{filename} not found in GitHub release {repo}@{tag}")
        asset = assets[filename]
        digest = str(asset.get("digest") or "").strip()
        if digest.lower().startswith("sha256:") and SHA256_RE.match(digest[7:].lower()):
            sha256 = digest[7:].lower()
            size_bytes = int(asset["size"])
        else:
            size_bytes, sha256 = self.download_and_hash(url, headers=self._gh_headers())
        return {
            "url": url,
            "revision": tag,
            "size_bytes": size_bytes,
            "sha256": sha256,
        }

    def resolve_url(self, url: str) -> dict[str, Any]:
        if HF_URL_RE.match(url):
            return self.resolve_hf_asset(url)
        if GH_RELEASE_URL_RE.match(url):
            return self.resolve_gh_asset(url)
        raise ValueError(f"Unsupported asset URL: {url}")


def iter_catalog_asset_refs(catalog: dict[str, Any]) -> list[tuple[str, dict[str, Any]]]:
    """Return (label, asset_dict) pairs for every downloadable asset in a schema v3 catalog."""
    refs: list[tuple[str, dict[str, Any]]] = []
    heavy = catalog.get("heavy_llm") or {}
    for cuda_key in ("cuda_12_4", "cuda_13_5"):
        pkg = heavy.get(cuda_key)
        if isinstance(pkg, dict):
            for part in ("bin", "cudart"):
                if isinstance(pkg.get(part), dict):
                    refs.append((f"heavy_llm.{cuda_key}.{part}", pkg[part]))
    for idx, item in enumerate(heavy.get("qwen4_35b_a3b") or []):
        refs.append((f"heavy_llm.qwen4_35b_a3b[{idx}]", item))
    for voice in catalog.get("piper_voices") or []:
        if voice.get("source") == "manual_or_community":
            continue
        for part in ("onnx", "json"):
            if isinstance(voice.get(part), dict):
                refs.append((f"piper_voices.{voice['id']}.{part}", voice[part]))
    for pipe_id, pipe in (catalog.get("comfyui_pipelines") or {}).items():
        for idx, item in enumerate(pipe.get("assets") or []):
            refs.append((f"comfyui_pipelines.{pipe_id}.assets[{idx}]", item))
    return refs


def validate_catalog_schema_v3(catalog: dict[str, Any]) -> list[str]:
    """Return list of schema errors (empty if valid schema v3)."""
    errors: list[str] = []
    if catalog.get("schema_version") != 3:
        errors.append(f"Expected schema_version=3, got {catalog.get('schema_version')!r}")
    raw_text = json.dumps(catalog)
    if "/resolve/main/" in raw_text:
        errors.append("Found unpinned '/resolve/main/' URL in catalog")
    refs = iter_catalog_asset_refs(catalog)
    if not refs:
        errors.append("No downloadable assets found in catalog")
    for label, asset in refs:
        url = str(asset.get("url") or "")
        rev = str(asset.get("revision") or "")
        size_bytes = asset.get("size_bytes")
        sha256 = str(asset.get("sha256") or "")
        if not url.startswith("https://"):
            errors.append(f"{label}: invalid url {url!r}")
        if "/resolve/main/" in url:
            errors.append(f"{label}: unpinned /resolve/main/ in url")
        if not rev or rev == "main":
            errors.append(f"{label}: invalid revision {rev!r}")
        if not isinstance(size_bytes, int) or size_bytes <= 0:
            errors.append(f"{label}: invalid size_bytes {size_bytes!r}")
        if not SHA256_RE.match(sha256):
            errors.append(f"{label}: invalid sha256 {sha256!r}")
    return errors


def update_catalog(catalog: dict[str, Any], resolver: CatalogResolver) -> dict[str, Any]:
    """Return a new schema_version=3 catalog with pinned revisions, sizes, and SHA-256 hashes."""
    updated = json.loads(json.dumps(catalog))
    updated["schema_version"] = 3

    heavy = updated.get("heavy_llm") or {}
    for cuda_key in ("cuda_12_4", "cuda_13_5"):
        pkg = heavy.get(cuda_key)
        if not isinstance(pkg, dict):
            continue
        bin_url = pkg.pop("bin_url", None) or (pkg.get("bin") or {}).get("url")
        cudart_url = pkg.pop("cudart_url", None) or (pkg.get("cudart") or {}).get("url")
        if bin_url:
            pkg["bin"] = resolver.resolve_url(bin_url)
        if cudart_url:
            pkg["cudart"] = resolver.resolve_url(cudart_url)

    for item in heavy.get("qwen4_35b_a3b") or []:
        meta = resolver.resolve_url(item["url"])
        item.update(meta)

    for voice in updated.get("piper_voices") or []:
        if voice.get("source") == "manual_or_community":
            continue
        onnx_url = voice.pop("onnx_url", None) or (voice.get("onnx") or {}).get("url")
        json_url = voice.pop("json_url", None) or (voice.get("json") or {}).get("url")
        if onnx_url:
            voice["onnx"] = resolver.resolve_url(onnx_url)
        if json_url:
            voice["json"] = resolver.resolve_url(json_url)

    for pipe in (updated.get("comfyui_pipelines") or {}).values():
        for item in pipe.get("assets") or []:
            meta = resolver.resolve_url(item["url"])
            item.update(meta)

    return updated


def check_catalog(catalog: dict[str, Any], resolver: CatalogResolver | None = None) -> list[str]:
    """Check schema v3 invariants and, when resolver is provided, verify live upstream metadata."""
    errors = validate_catalog_schema_v3(catalog)
    if errors or resolver is None:
        return errors
    for label, asset in iter_catalog_asset_refs(catalog):
        live = resolver.resolve_url(asset["url"])
        if live["size_bytes"] != asset["size_bytes"]:
            errors.append(f"{label}: size_bytes drift (catalog={asset['size_bytes']}, live={live['size_bytes']})")
        if live["sha256"] != asset["sha256"]:
            errors.append(f"{label}: sha256 drift (catalog={asset['sha256']}, live={live['sha256']})")
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Update or verify model-catalog.json hashes.")
    parser.add_argument("--catalog", type=Path, default=DEFAULT_CATALOG, help="Path to model-catalog.json")
    parser.add_argument("--check", action="store_true", help="Verify catalog without modifying it")
    parser.add_argument("--offline", action="store_true", help="With --check, validate schema only without network calls")
    args = parser.parse_args(argv)

    catalog = json.loads(args.catalog.read_text(encoding="utf-8"))

    if args.check and args.offline:
        errs = check_catalog(catalog, resolver=None)
        if errs:
            for e in errs:
                print(f"[FAIL] {e}", file=sys.stderr)
            return 1
        print(f"[OK] Catalog schema v3 valid ({len(iter_catalog_asset_refs(catalog))} assets checked offline)")
        return 0

    with httpx.Client(timeout=httpx.Timeout(60.0, connect=15.0), follow_redirects=True) as client:
        resolver = CatalogResolver(client)
        if args.check:
            errs = check_catalog(catalog, resolver=resolver)
            if errs:
                for e in errs:
                    print(f"[FAIL] {e}", file=sys.stderr)
                return 1
            print(f"[OK] Catalog hashes verified against upstream ({len(iter_catalog_asset_refs(catalog))} assets)")
            return 0

        updated = update_catalog(catalog, resolver)
        errs = validate_catalog_schema_v3(updated)
        if errs:
            for e in errs:
                print(f"[FAIL] {e}", file=sys.stderr)
            return 1
        args.catalog.write_text(json.dumps(updated, indent=2) + "\n", encoding="utf-8", newline="\n")
        print(f"[OK] Updated {args.catalog} to schema_version=3 ({len(iter_catalog_asset_refs(updated))} assets)")
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
