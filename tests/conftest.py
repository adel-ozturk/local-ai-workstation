"""Shared module loader for unit tests."""

import importlib.util
import sys
from pathlib import Path
from types import ModuleType

REPO_ROOT = Path(__file__).resolve().parent.parent


def resolve_repo_path(rel: str) -> Path:
    path = REPO_ROOT / rel
    if path.is_file():
        return path
    raise FileNotFoundError(f"{rel} does not exist under {REPO_ROOT}")


def load_project_module(module_name: str, rel: str) -> ModuleType:
    path = resolve_repo_path(rel)
    spec = importlib.util.spec_from_file_location(module_name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f"Unable to load spec for {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module
