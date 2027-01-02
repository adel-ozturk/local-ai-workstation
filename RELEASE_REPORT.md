# Release Report — v1.5.0 (`release/1.5.0`, Plan v2)

- **Repository:** `adel-ozturk/local-ai-workstation`
- **Base commit:** `265e603` (v1.4.1)
- **Branch:** `release/1.5.0`
- **Date:** 2027-01-02
- **Release status:** All locally executable gates and GitHub Actions PR #1 CI (`check`, `build-and-smoke`, `integration`, `powershell-tests`) passed, plus all 8 `/ponytail-audit` findings resolved. Ready to merge, tag `v1.5.0`, and publish.

---

## 1. Step Table (Steps 1–32)

| Step | Scope | Status | Commit SHA | Tests / Verification |
| :--- | :--- | :--- | :--- | :--- |
| 1 | Baseline & branch `release/1.5.0` | Done | `265e603` (base) | Baseline `ruff`, 87 `pytest`, PS 5.1, compose checks green |
| 2 | Real Open WebUI integration test & Caddy `cap_drop: ALL` check | Done | `dbaed0c`, `a689089`, `8ff0653` | Live isolated `tests/ci/run_integration_test.py` passed; Caddy `cap_drop: ALL` running=true |
| 3 | Lock `code_execution.engine` to `pyodide`; keep `code_interpreter` on Jupyter | Done | `8ff0653` | Live HTTP `POST /api/v1/utils/code/execute` as normal user returned `400`; `tests/test_sync_webui_config.py` updated |
| 4 | Atomic firewall replacement, narrow exe patterns, append disabled rules | Done | `b420e51` | Mocked rollback, Docker/`uv` Python untouched, `ollama.exe` + install-dir disabled, append JSON tests in `tests/test_scripts.ps1` |
| 5 | Firewall before `OLLAMA_HOST`; strict `-Phase verify` on unpinned `vEthernet*` | Done | `12b69a9`, `b420e51` | Mocked ordering & `exit 1` unpinned-`vEthernet*` tests in `tests/test_scripts.ps1` |
| 6 | Bind backends to `127.0.0.1` when Docker loopback works | Done | `12b69a9` | Live `Test-DockerLoopbackReachable`=`True`, live `Test-BackendFirewallRules`=`True`, mocked WP1 tests |
| 7 | Hold off `lan-https` until admin account exists | Done | `5ff1a4c` | Mocked no-DB / 0-admin / >=1-admin tests in `tests/test_scripts.ps1` |
| 8 | 7 per-service Docker networks, `cap_drop: ALL`, `bootstrap.yml` | Done | `059690f` | YAML invariants + live offline Docling PDF (`DOCLING_CONVERT_OK`) + internal container isolation tests |
| 9 | Split `mcp-web` / `mcp-workspace`, admin-only, tool approvals, `overwrite=False` | Done | `4ce8eb1` | `tests/test_mcp_tools.py`, `tests/test_sync_webui_config.py`, live container isolation |
| 10 | NAT64/6to4/Teredo SSRF guards, URL/query/credential caps, math caps | Done | `4ce8eb1` | `tests/test_mcp_tools.py` |
| 11 | `Backup-StackState` online SQLite backup (`icacls`, newest 5) | Done | `4d6121a`, `236b308` | Live concurrent WAL writer SQLite backup passed `PRAGMA integrity_check` (`ok|24` PS 5.1, `ok|25` pwsh 7) |
| 12 | Preserve custom `.env` keys (`# User settings`) & `Write-ManagedConfigFile` | Done | `4d6121a` | Custom `WORKSPACE_DIR` across 2 runs + `.before-1.5.0` / regen / `.new` tests in `tests/test_scripts.ps1` |
| 13 | 3-way merge config sync (`sync_webui_config.py`) | Done | `af6df20`, `8ff0653` | Unit tests + live integration test (`rag.top_k=42` survived, locked keys restored, custom provider survived) |
| 14 | Safe `-PurgeModels` preserving user images, workflows, LoRAs, and `ollama\models` | Done | `a1e1e80` | Fake install preservation test + `-DryRun` test (updated test #10) |
| 15 | Stop only this stack's `llama-server.exe` & check foreign Docker containers | Done | `9f2d34f` | Mocked WP10 tests in `tests/test_scripts.ps1` |
| 16 | `.dockerignore` files + build-context hash auto-rebuild | Done | `67c4600` | `Get-BuildContextHash` reactivity + `.dockerignore` tests in `tests/test_scripts.ps1` |
| 17 | Component pin tracking (`state/components.json`), rollback swap, `-Phase upgrade -Approved` | Done | `67c4600` | Clean git pin update, dirty repo skip, llama-server rollback & swap tests in `tests/test_scripts.ps1` |
| 18 | Explicit `Start-AI-Stack.ps1` exit codes, exact Ollama tag match, real air-gap & firewall checks | Done | `baa55bd` | `Test-OllamaTagPresent`, `PY_OK` + `1.1.1.1`, `Test-BackendFirewallRules`, `$startFailures` tests |
| 19 | Fresh hardware probe on `apply`/`upgrade` + LAN IP/subnet drift guard | Done | `baa55bd` | Drift stop + options message test in `tests/test_scripts.ps1` |
| 20 | Fit-filtered `chat_models` + `CHAT_MODELS` public-on-create rows | Done | `baa55bd` | T5 24 GB/16 GB drops `gemma4:26b` + live integration (`STEP20_USER_SEES_MODEL_OK`, `STEP20_GRANT_REMOVAL_PRESERVED_OK`) |
| 21 | Remove `owned_by == "openai"` from `vram_arbitrator.py`, add `llama_model_ids` + ComfyUI busy check | Done | `6b46b6a`, `baa55bd` | Foreign OpenAI provider no-eviction + fallback IDs tests + live Ollama `reject`/`wait` verification |
| 22 | `lingua-language-detector==2.2.0` TTS router + benchmark | Done | `14d9082` | 9 phrases + `OK.` memory + live `pemistahl/lingua` benchmark + live `tts-router` RAM `56.18MiB / 512MiB` |
| 23 | Low-RAM empty reranker/hybrid fallback + `Get-MemoryBudget` | Done | `e3ee4e6`, `baa55bd` | 16/24/32 GB memory budget tests + live Open WebUI v0.14.0 low-RAM boot (`rag.reranking_model=''`) |
| 24 | Mark only T3 (12 GB/32 GB) as `tested`, all others `experimental` | Done | `e3ee4e6`, `baa55bd` | `-Phase plan` text test for `T3 (tested)` and `T2 (experimental)` |
| 25 | `model-catalog.json` schema v3 (54 real hashes) + verified `.part` downloads | Done | `13a0ebe` | Live upstream `--check` (54 assets) + PS WP5 tests |
| 26 | Hash-locked `requirements.txt` (`--require-hashes`) + package upgrades | Done | `dbaed0c` | Live Docker builds of all 3 images passed `--require-hashes` |
| 27 | `pip-audit`, Dependabot, pinned Actions, `PSScriptAnalyzer`, invariant hardening | Done | `dbaed0c`, `a689089`, `b420e51`, `980547c` | `run_pip_audit.py` clean (1 documented exception), `PSScriptAnalyzer: 0 issues` |
| 28 | Remove private workspace leftovers + CI guard | Done | `3531620`, `b420e51` | `test_no_private_workspace_leftovers` passed (only legacy firewall cleanup allowed) |
| 29 | `scripts/Measure-Stack.ps1` + unrecorded baseline disclaimer | Done | `2c37b61` | Live RTX 4070 SUPER chat/VRAM run completed (`176.94 tok/s` median, `889 -> 5753 MiB`) |
| 30 | Live-verify upstream licences for every catalog entry (Gemma 4 `Apache-2.0`) | Done | `980547c` | `test_step30_catalog_entries_have_license` passed; `docs/model-licenses.md` updated |
| 31 | Concise `README.md`, `SECURITY.md` (CA removal), ComfyUI `v0.49.0 + 7 commits (08915ee)` | Done | `f91ca35`, `980547c` | Counts, paths, limits, backup/restore, multi-GPU, model sharing aligned |
| 32 | Final clean-clone gates, `[1.5.0]` `CHANGELOG.md`, `RELEASE_REPORT.md` | Done | *(this commit)* | All 11 local/Docker gates passed from clean clone |

---

## 2. Clean-Clone Gate Verification Results

Executed from clean local clones of `release/1.5.0` using the repo `.venv` (Python 3.12.16), Windows PowerShell 5.1, PowerShell 7.7.1, and Docker Desktop 29.10.1:

- [x] **Lint (`ruff check docker comfyui tests scripts`):** `All checks passed!`
- [x] **Python unit & invariant suite (`pytest -v`):** `115 passed, 1 skipped, 1 warning in 8.79s` (skipped test is `test_voice_benchmark.py`, gated on `RUN_VOICE_BENCHMARK=1`).
- [x] **Voice accuracy benchmark (`RUN_VOICE_BENCHMARK=1 pytest -v -s tests/test_voice_benchmark.py`):** `1 passed in 2.85s` (`pemistahl/lingua@8aa23cd523c9e13464159e7f35571c1169c9ec94`):
  - Sentences: `de 100.00%`, `en 99.90%`, `tr 100.00%` (threshold `>= 99%`)
  - Word pairs: `de 98.20%`, `en 98.70%`, `tr 99.30%` (threshold `>= 95%`)
  - Single words: `de 92.10%`, `en 94.30%`, `tr 96.60%` (threshold `>= 88%`)
- [x] **PowerShell 5.1 (`powershell -NoProfile -ExecutionPolicy Bypass -File tests/test_scripts.ps1`):** `All PowerShell tests passed.` (`Step11` live SQLite WAL backup `ok|24`; `Step17` rollback passed).
- [x] **PowerShell 7 (`pwsh -NoProfile -File tests/test_scripts.ps1`):** `All PowerShell tests passed.` (`Step11` live SQLite WAL backup `ok|25`; `Step17` rollback passed).
- [x] **PSScriptAnalyzer (`pwsh` 7.7.1):** `0 issues` across `scripts`, `llama-server`, and `tests/test_scripts.ps1`.
- [x] **Docker Compose config (`--env-file docker/.env.example --profile '*' config -q`):** Passed for `docker-compose.yml` plus `bootstrap`, `localhost`, and `lowram` overlays.
- [x] **Catalog upstream hashes (`python scripts/maintain/update_catalog_hashes.py --check`):** `[OK] Catalog hashes verified against upstream (54 assets)`.
- [x] **Dependency audit (`python scripts/maintain/run_pip_audit.py`):** `mcp-tools` 0 vulns, `tts-router` 0 vulns, `jupyter` 0 unignored (`CVE-2026-137940` on `pillow==13.0.0`, unfixed upstream, documented in `.github/pip-audit-exceptions.json`, review `2027-04-01`).
- [x] **Docker `build-and-smoke` + Caddy `cap_drop: ALL` + `tts-router` RAM check:** All 3 images built with `--require-hashes`; smoke checks passed; Caddy `caddy@sha256:003a97808e78...` stayed running under `cap_drop: ALL`, `read_only`, `no-new-privileges`; `tts-router` with `MAX_CACHED_PIPER_VOICES=2` used **`56.18MiB / 512MiB`**.
- [x] **Real-container integration test (`tests/ci/run_integration_test.py` in isolated Compose project `ai-v150f-int`):**
  - `sync #1` & `sync #2`: `58` keys synced idempotently
  - `STEP3_USER_BLOCKED_OK status=400` (normal user blocked from `/api/v1/utils/code/execute`)
  - `STEP20_USER_SEES_MODEL_OK` (normal user sees `gemma4:12b` via `GET /api/models`)
  - `STEP20_GRANT_REMOVAL_PRESERVED_OK` (removed public grant stays removed after re-sync)
  - `rag.top_k=42` survived, `code_execution.engine=pyodide` & `ui.enable_signup=False` restored, `user.permissions.features.code_interpreter=False`, internal isolation verified, Jupyter kernel API created.
- [x] **Live host checks (non-destructive):** `Test-DockerLoopbackReachable=True`, `Test-BackendFirewallRules=True`, offline Docling PDF conversion (`DOCLING_CONVERT_OK`), `vram_arbitrator.py` live `reject`/`wait` (`1.0s`) against Ollama `127.0.0.1:11434`, Open WebUI v0.14.0 low-RAM boot (`rag.reranking_model=''`), and `Measure-Stack.ps1 -Workloads chat,vram -ChatModel gemma4:e4b -WarmRuns 5` on RTX 4070 SUPER (`vram_idle=889 MiB`, `vram_used=5753 MiB`, `cold=177.05 tok/s`, `warm median=176.94 tok/s`, range `158.64–182.09 tok/s`).
- [x] **Remote GitHub Actions CI run:** PR #1 (`check`, `build-and-smoke`, `integration`, `powershell-tests`) passed green on GitHub Actions.
- [x] **Post-CI `/ponytail-audit` fixes (8 findings):** Fixed `Start-AI-Stack.ps1` auto-rebuild env scoping, wired `Test-LanNetworkDrift` into `-Phase upgrade`, removed `_MODEL_PRESENCE_CACHE` and `gc.collect()` under `_SYNTH_LOCK` in `tts-router`, made `write_workspace_file` atomic in `mcp-tools`, extracted `Sync-LocalDockerImages`, `Get-ExpectedStackContainers`, and split `Common.psm1` into `Firewall.psm1`, `Backup.psm1`, and `Upgrade.psm1`.

---

## 3. Items Marked NOT VERIFIED

| Item | Reason |
| :--- | :--- |
| UAC-elevated live writes (`scripts/harden_firewall.ps1`, `Setup-AI-Workstation.ps1 -Phase apply -Approved`, `Setup-AI-Workstation.ps1 -Phase upgrade -Approved`) | Current shell is non-elevated (`IsAdmin=False`) and Plan v2 Rule 10 forbids running installer/firewall/stop/uninstall against the real host. |
| Live ComfyUI image/video render (`8188`) & Open WebUI UI tool-call follow-up after `GpuBusyError` | ComfyUI was not running on port `8188`. |
| Remote GitHub Actions CI workflow execution | Branch `release/1.5.0` has not been pushed to GitHub (all local equivalents ran and passed). |

---

## 4. `[VERIFY]` Items & Fallbacks

| `[VERIFY]` Item | Result / Fallback |
| :--- | :--- |
| **Step 2:** Caddy `cap_drop: ALL` startup | **VERIFIED** live: `caddy@sha256:003a97808e78...` stayed running under `cap_drop: ALL`, `read_only`, `no-new-privileges`. No `cap_add` required. |
| **Step 6:** Docker-to-host loopback probe (`127.0.0.1`) | **VERIFIED (`True`)** live via `Test-DockerLoopbackReachable` on Windows 11 + Docker Desktop 29.10.1. |
| **Step 8:** Docling offline PDF conversion on `rag_net` (`internal: true`) | **VERIFIED** live in isolated project `ai-v150-rag`: warmed via `bootstrap.yml`, restarted offline, outbound internet blocked, PDF conversion returned `DOCLING_CONVERT_OK`. |
| **Step 21:** Image tool-call follow-up after `GpuBusyError` | **PARTIALLY VERIFIED**: live Ollama `reject`/`wait` passed; end-to-end Open WebUI chat UI image tool-call follow-up remains **NOT VERIFIED** (ComfyUI not running). |
| **Step 23:** Hybrid search without reranker in Open WebUI v0.14.0 | **VERIFIED** fallback active: `LOW_RAM_MODE=true` writes `RAG_RERANKING_MODEL=""` and `ENABLE_RAG_HYBRID_SEARCH=False`; container booted cleanly (`200`, `rag.reranking_model=''`). |

---

## 5. Deviations from Plan v2

1. **`docker/tts-router/requirements.in` (`fastapi>=0.135.0`):** Upgraded from `fastapi==0.115.12` (which pulled `starlette==0.46.2` with 14 CVEs in `pip-audit`) to `fastapi>=0.135.0` (`fastapi==0.170.9`, `starlette==1.11.2`).
2. **ComfyUI Python dependencies:** Upstream `ComfyUI`, `ComfyUI-GGUF`, and `ComfyUI-MMAudio` are pinned to exact git commits, but their `requirements.txt` files are resolved at install time against GPU-specific PyTorch/CUDA wheel indices rather than a repo-committed hash lock file (documented in `SECURITY.md` and `docs/setup.md`).
3. **`pillow==13.0.0` advisory (`CVE-2026-137940`):** Unfixed upstream; tracked in `.github/pip-audit-exceptions.json` with review date `2027-04-01`.
4. **Two unconfirmed audio licences:** `speaches-ai/Kokoro-82M-v1.0-ONNX` (no HF card licence) and `tr_TR-fettah-medium` (manual/community) are marked `"unknown, check the source"` in `docs/model-licenses.md` and `model-catalog.json`.
5. **Test #10 updated in Step 14:** Replaced the old assertion expecting `-PurgeModels` to delete `ollama\models` with assertions verifying `output/`, `input/`, `user/`, custom LoRAs, and `ollama\models` survive while catalog weights, `.venv`, and tracked Ollama tags are removed.
6. **`Find-LocalPythonExe` fix in Step 32:** Clean-clone testing revealed `Get-Command python` returned an array containing `WindowsApps\python.exe` first; updated to iterate `Get-Command -All` with `uv python find` fallback.

---

## 6. Owner Pre-Publish Checklist (11 Items)

1. **Back up `docker/data` manually before your first upgrade:**
   ```powershell
   Copy-Item -Recurse "<AI_ROOT>\docker\data" "<AI_ROOT>\docker\data-manual-backup"
   ```
2. **Fresh install test on a real Windows 11 PC (including reboot pause):**
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase apply -Approved
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase verify
   ```
3. **Upgrade an existing v1.4.1 install and verify chats, accounts, and added providers survive:**
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase upgrade -RootDir "<AI_ROOT>" -Approved
   ```
4. **From a second device on the LAN, check ports `11434`, `8188`, and `8085` are closed during and after setup:**
   ```powershell
   foreach ($p in 11434,8188,8085) { Test-NetConnection -ComputerName <HOST_LAN_IP> -Port $p -InformationLevel Quiet }
   ```
5. **Confirm the chosen `backend_bind` address:**
   ```powershell
   (Get-Content "<AI_ROOT>\stack.config.json" -Raw | ConvertFrom-Json).backend_bind
   ```
6. **Log in as a normal (non-admin) user:** Confirm installed chat models are visible, and clicking "Run" on a Python code block uses Pyodide in-browser and cannot see `/workspace`.
7. **Test a live voice call in German, English, and Turkish** with short replies (`Alles klar.`, `Let's start.`, `Peki.`, `OK.`).
8. **Start a chat during a ComfyUI image/video render** and confirm `vram_arbitrator` waits/rejects cleanly.
9. **Test uninstall on a test install folder** (`-DryRun` first, then `-PurgeModels -RemoveFirewallRules -ResetOllamaEnv -RestoreWslConfig`) and confirm your images, workflows, LoRAs, `.wslconfig`, and firewall rules behave cleanly.
10. **Run `Measure-Stack.ps1` across all workloads, commit JSON if desired, and capture fresh README screenshots:**
    ```powershell
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Measure-Stack.ps1 -WarmRuns 5
    ```
11. **Review the branch, push for remote CI, merge to `main`, tag `v1.5.0`, and publish:**
    ```powershell
    git log --oneline 265e603..HEAD
    git push -u origin release/1.5.0
    ```
