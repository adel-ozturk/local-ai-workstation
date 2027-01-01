# Release Report — v1.5.0 (`release/1.5.0`)

- **Repository:** `adel-ozturk/local-ai-workstation` (`D:\AI-github-export`)
- **Base commit:** `265e603` (v1.4.1)
- **Branch:** `release/1.5.0`
- **Date:** 2027-01-01
- **Release status:** Local gates verified on `release/1.5.0`; not pushed, tagged, or published.

---

## 1. Work Package Summary (WP0–WP15)

| WP | Scope | Status | Commit SHA | Tests Added / Updated |
|---|---|---|---|---|
| WP0 | Baseline & branch `release/1.5.0` | Done | `265e603` (base) | Baseline verified (`ruff`, 87 `pytest`, PS 5.1, `docker compose config`) |
| WP1 | Eliminate pre-firewall `0.0.0.0` exposure window | Done | `12b69a9` | Mocked WP1 PowerShell tests in `tests/test_scripts.ps1` (loopback bind, firewall guard, `-SkipFirewall`, `Install-Prereqs` no-Ollama-touch, `Setup-AI-Workstation` ordering) |
| WP2 | Hold off `lan-https` until admin user exists | Done | `5ff1a4c` | Mocked WP2 PowerShell tests in `tests/test_scripts.ps1` (`Test-AdminExists`, `Resolve-EffectiveComposePlan`, localhost overlay & CORS hold-off) |
| WP3 | Per-service internal Docker networks, `cap_drop: [ALL]`, bootstrap overlay | Done | `059690f` | Structured YAML network/capability assertions in `tests/test_repo_invariants.py` |
| WP4 | Split `mcp-web` / `mcp-workspace`, SSRF/math/write hardening, admin-only MCP | Done | `4ce8eb1` | WP4 tests in `tests/test_mcp_tools.py` & `tests/test_sync_webui_config.py` (NAT64/6to4/Teredo, URL/query/credential SSRF, `round()` digits cap, int bit-length cap, `overwrite=False`, toolset split) |
| WP5 | Model catalog `schema_version: 3` (54 real hashes) & verified downloads | Done | `13a0ebe` | `tests/test_update_catalog_hashes.py` + WP5 PowerShell tests in `tests/test_scripts.ps1` (`.part` verify, retry-once, truncated reject, resume, legacy mismatch guard, `-ReplaceMismatched`) |
| WP6 | 3-way merge config sync (`sync_webui_config.py`) | Done | `af6df20` | WP6 tests in `tests/test_sync_webui_config.py` (3-way merge, `SECURITY_LOCKED_KEYS`, user connection/preset preservation, `--reset-managed`, hashed secret tracking) |
| WP7 | `lingua-language-detector==2.2.0` TTS router & benchmark | Done | `14d9082` | WP7 tests in `tests/test_tts_router.py` (9 required phrases + `OK.` memory) & `tests/test_voice_benchmark.py` (real `pemistahl/lingua` corpus) |
| WP8 | `vram_arbitrator.py` v1.3.0 (`busy_policy`, `GpuBusyError`) | Done | `6b46b6a` | WP8 tests in `tests/test_vram_arbitrator.py` (`wait`/`reject`/`allow`, `GpuBusyError`, ComfyUI busy check without llama key) |
| WP9 | Low-RAM reranker/hybrid fallback, `Get-MemoryBudget`, tier honesty | Done | `e3ee4e6` | WP9 PowerShell tests in `tests/test_scripts.ps1` (`Get-MemoryBudget` ok/warn/block, `T3` only `tested`, `LOW_RAM_MODE` env, `Init-StackConfig` memory gate) |
| WP10 | Uninstall/Stop safety (firewall, `OLLAMA_*`, `.wslconfig`, scoped kill, external Docker check) | Done | `9f2d34f` | WP10 PowerShell tests in `tests/test_scripts.ps1` (`.wslconfig.ai-stack-original`, `-DryRun`, `-RestoreWslConfig` edit detection, external container check) |
| WP11 | Hash-locked Python requirements, `pip-audit`, Dependabot, pinned Actions CI | Done | `dbaed0c` | `scripts/maintain/run_pip_audit.py`, `tests/ci/run_integration_test.py`, expanded `.github/workflows/ci.yml` |
| WP12 | Remove private-workspace leftovers | Done | `3531620` | `test_no_private_workspace_leftovers` in `tests/test_repo_invariants.py` |
| WP13 | Repeatable benchmark harness (`Measure-Stack.ps1`) & `vram-notes.md` labels | Done | `2c37b61` | WP13 PowerShell tests in `tests/test_scripts.ps1` (`Get-BenchmarkSummary`, `WarmRuns < 5` guard, `-DryRun` JSON plan) |
| WP14 | Rewrite `README.md`, add `SECURITY.md`, `docs/architecture.md`, `docs/model-licenses.md`, `docs/upgrade-1.4-to-1.5.md` | Done | `f91ca35` | Verified against `tests/test_repo_invariants.py` and `tests/test_scripts.ps1` |
| WP15 | Version bump (`1.5.0`), `CHANGELOG.md`, clean-clone gates, `RELEASE_REPORT.md` | Done | *(this commit)* | All 7 clean-clone gates re-run and passed |

---

## 2. Clean-Clone Gate Verification Results

Executed from a clean local clone of `release/1.5.0` (`$env:TEMP\local-ai-workstation-v150-clean`) using `D:\AI-github-export\.venv` (Python 3.12.16):

- [x] **Lint (`ruff check docker comfyui tests scripts`):** `All checks passed!`
- [x] **Python unit & invariant suite (`pytest -v`):** `111 passed, 1 skipped, 1 warning in 8.35s` (the 1 skipped test is `test_voice_benchmark.py`, gated on `RUN_VOICE_BENCHMARK=1`).
- [x] **Voice language-detection benchmark (`RUN_VOICE_BENCHMARK=1 pytest -v tests/test_voice_benchmark.py`):** `1 passed in 2.51s` against `pemistahl/lingua@8aa23cd523c9e13464159e7f35571c1169c9ec94`:
  - Sentences: `de 100.0%`, `en 99.9%`, `tr 100.0%` (threshold `>= 98%`)
  - Word-pairs: `de 98.2%`, `en 98.7%`, `tr 99.3%` (threshold `>= 90%`)
  - Single-words: `de 92.1%`, `en 94.3%`, `tr 96.6%` (threshold `>= 80%`)
- [x] **PowerShell 5.1 script tests (`powershell -NoProfile -ExecutionPolicy Bypass -File tests/test_scripts.ps1`):** `All PowerShell tests passed.` (14 scripts AST-parsed + unit/WP1/WP2/WP5/WP9/WP10/WP13 tests).
- [x] **Docker Compose config validation (`--env-file docker/.env.example --profile '*' config -q`):** Passed for `docker/docker-compose.yml` plus `bootstrap`, `localhost`, and `lowram` overlays.
- [x] **Model catalog upstream hash check (`python scripts/maintain/update_catalog_hashes.py --check`):** `[OK] Catalog hashes verified against upstream (54 assets)`.
- [x] **Python dependency audit (`python scripts/maintain/run_pip_audit.py`):**
  - `docker/mcp-tools/requirements.txt`: `No known vulnerabilities found`
  - `docker/tts-router/requirements.txt`: `No known vulnerabilities found`
  - `docker/jupyter/requirements.txt`: `No known vulnerabilities found, 1 ignored` (`CVE-2026-137940` on `pillow==13.0.0`, unfixed upstream, tracked in `.github/pip-audit-exceptions.json` with review date `2027-04-01`).
- [x] **PowerShell 7 (`pwsh` 7.7.1) script tests (`pwsh -NoProfile -File tests/test_scripts.ps1`):** `All PowerShell tests passed.`
- [x] **PSScriptAnalyzer (`Invoke-ScriptAnalyzer` via `pwsh` 7.7.1):** `0 issues` across `scripts`, `llama-server`, and `tests/test_scripts.ps1`.
- [x] **Docker `build-and-smoke` (Docker Desktop 29.10.1):** `local/mcp-tools:ci`, `local/tts-router:ci`, and `local/jupyter-sandbox:ci` all built cleanly with `pip install --no-cache-dir --require-hashes -r /tmp/requirements.txt`; smoke checks passed (`mcp-tools` rejected `MCP_TOOLSET=bogus` with exit 1, `tts-router` detected `'de'` via `lingua`, `jupyter-sandbox` rejected placeholder `JUPYTER_TOKEN` with exit 1).
- [x] **Docker real-container integration (`tests/ci/run_integration_test.py` in isolated Compose project `ai-v150-int`):** `[OK] All CI integration checks passed.` Verified real Open WebUI v0.14.0 boot, idempotent `sync_webui_config.py` (59 keys, 2 runs), user OpenAI provider survival, `local-mcp-web`/`local-mcp-workspace` registration, `chat.tool_permissions`, `internal: true` isolation on `jupyter` and `mcp-workspace` (no outbound internet and no `host.docker.internal:11434`), and live Jupyter kernel API creation.
- [x] **WP1 live Docker loopback probe (`Test-DockerLoopbackReachable`):** Returned `True` on Windows 11 + Docker Desktop 29.10.1.
- [ ] **UAC / Windows Firewall, live GPU stack, and remote GitHub Actions CI run:** **NOT VERIFIED** (not executed in this session to avoid modifying the live workstation or pushing to GitHub).

---

## 3. Items Marked NOT VERIFIED

| Item | Reason |
|---|---|
| Windows Firewall / UAC elevation (`scripts/harden_firewall.ps1`, `Setup-AI-Workstation.ps1 -Phase apply -Approved`) | Requires interactive UAC elevation and modifies live host firewall, `OLLAMA_HOST`, and `.wslconfig`. |
| Live GPU / VRAM arbitration, Ollama, llama-server, ComfyUI, Docling offline PDF, and `scripts/Measure-Stack.ps1` real runs | Live GPU stack not restarted/modified in this session (`Measure-Stack.ps1` verified via `-DryRun` and unit tests). |
| Remote GitHub Actions CI workflow execution | Branch `release/1.5.0` has not been pushed to GitHub (all local equivalents of the CI jobs were executed and passed). |

---

## 4. `[VERIFY]` Items & Fallbacks

| `[VERIFY]` Item | Result / Fallback |
|---|---|
| **WP1:** Docker-to-host loopback probe (`host.docker.internal` -> `127.0.0.1`) | **VERIFIED (`True`)** live via `Test-DockerLoopbackReachable` on Windows 11 + Docker Desktop 29.10.1. `127.0.0.1` default backend bind works without requiring `0.0.0.0`. |
| **WP3:** Docling offline PDF conversion on `rag_net` (`internal: true`) | **NOT VERIFIED** live. Added `docker/docker-compose.bootstrap.yml` and `-BootstrapOnline` flow in `Start-AI-Stack.ps1` to pre-warm Docling/Hugging Face caches before normal offline `internal: true` runs. |
| **WP8:** Open WebUI image tool-call follow-up after `GpuBusyError` | **NOT VERIFIED** live. `vram_arbitrator.py` v1.3.0 raises `GpuBusyError` outside the broad `except` in `inlet` (verified by unit tests) so Open WebUI surfaces the busy message cleanly instead of silently proceeding. |
| **WP9:** Open WebUI hybrid search with empty `RAG_RERANKING_MODEL` | **NOT VERIFIED** live. Applied the conservative fallback: `LOW_RAM_MODE=true` sets `RAG_RERANKING_MODEL=` (empty) and `ENABLE_RAG_HYBRID_SEARCH=False`, and `Start-AI-Stack.ps1` / `Test-AI-Stack.ps1` skip reranker checks in low-RAM mode. |

---

## 5. Deviations from `FIX_PLAN.md`

1. **`docker/tts-router/requirements.in` (`fastapi>=0.135.0`):** Upgraded from `fastapi==0.115.12` (which pulled `starlette==0.46.2` with 14 CVEs reported by `pip-audit`) to `fastapi>=0.135.0` (resolved `fastapi==0.170.9`, `starlette==1.11.2`), clearing all 14 Starlette CVEs.
2. **ComfyUI Python dependencies:** ComfyUI and its custom nodes are installed into a user-local venv at runtime and are not hash-locked in this repo. This supply-chain gap is documented explicitly in `SECURITY.md` and `docs/setup.md`.
3. **`pillow==13.0.0` advisory (`CVE-2026-137940`):** Unfixed upstream at release time; documented in `.github/pip-audit-exceptions.json` with review date `2027-04-01`.

---

## 6. Owner Pre-Publish Checklist

Run these on your Windows 11 workstation before tagging `v1.5.0`:

1. **Review the branch diff against `v1.4.1`:**
   ```powershell
   git -C D:\AI-github-export log --oneline 265e603..HEAD
   git -C D:\AI-github-export diff --stat 265e603..HEAD
   ```
2. **Push `release/1.5.0` and open a PR to verify all GitHub Actions CI jobs (including `pwsh`, `PSScriptAnalyzer`, Docker build-and-smoke, integration, voice benchmark, catalog hash check, `pip-audit`):**
   ```powershell
   git -C D:\AI-github-export push -u origin release/1.5.0
   ```
3. **Test fresh install on a clean Windows 11 host (or VM) with UAC:**
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase apply -Approved
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase verify
   ```
4. **Verify WP1 live:** Confirm `stack.config.json` records `backend_bind: "127.0.0.1"` when Docker loopback works, or `0.0.0.0` only after firewall rules are present.
5. **Verify WP2 live:** Confirm Caddy (`lan-https`) stays off until the first admin user is created in Open WebUI, then comes up on the next `Start-AI-Stack.ps1` run.
6. **Verify WP3 live:** Run `Start-AI-Stack.ps1 -BootstrapOnline` once, restart normally, and upload a PDF in Open WebUI to confirm offline Docling conversion on `rag_net`.
7. **Verify WP8 live:** Trigger a ComfyUI image generation while sending a chat prompt to confirm `vram_arbitrator.py` `busy_policy` (`wait`/`reject`) behaves as expected.
8. **Run the repeatable benchmark harness and commit the result JSON if desired:**
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Measure-Stack.ps1 -WarmRuns 5
   ```
9. **Capture fresh README screenshots** (Open WebUI chat, ComfyUI image generation, voice/RAG) if you want visuals in `README.md`.
10. **Merge `release/1.5.0` to `main`, tag `v1.5.0`, and publish the GitHub Release:**
    ```powershell
    git -C D:\AI-github-export checkout main
    git -C D:\AI-github-export merge --no-ff release/1.5.0
    git -C D:\AI-github-export tag -a v1.5.0 -m "v1.5.0"
    git -C D:\AI-github-export push origin main v1.5.0
    ```
