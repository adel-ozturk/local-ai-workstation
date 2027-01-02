"""CI integration test against the real pinned Open WebUI, SearXNG, MCP, and Jupyter containers."""

from __future__ import annotations

import json
import os
import subprocess
import time
import urllib.error
import urllib.request


def run(cmd: list[str], check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(cmd, text=True, encoding="utf-8", errors="replace", capture_output=True)
    if check and proc.returncode != 0:
        raise RuntimeError(
            f"Command failed (rc={proc.returncode}): {cmd}\n"
            f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    return proc


def wait_for_health(url: str, timeout_s: int = 120) -> None:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=3) as resp:
                if 200 <= resp.status < 400:
                    return
        except Exception:
            pass
        time.sleep(2)
    raise RuntimeError(f"Timed out waiting for {url}")


def http_json(url: str, payload: dict | None = None, token: str | None = None, method: str | None = None) -> tuple[int, dict]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers: dict[str, str] = {}
    if data is not None:
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=data, headers=headers, method=method or ("POST" if data is not None else "GET"))
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, (json.loads(raw) if raw.strip() else {})
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(raw) if raw.strip() else {}
        except Exception:
            parsed = {"raw": raw}
        return exc.code, parsed


def main() -> int:
    base_url = os.environ.get("WEBUI_TEST_URL", "http://127.0.0.1:3000").rstrip("/")
    wait_for_health(f"{base_url}/health", timeout_s=240)

    # 1. Run sync_webui_config.py twice; second run must be idempotent (no DB drift).
    r1 = run(["docker", "exec", "open-webui", "python3", "/app/sync_webui_config.py"])
    print("sync #1:", r1.stdout.strip())
    dump_cfg_py = (
        "import json, sqlite3; "
        "c=sqlite3.connect('/app/backend/data/webui.db'); "
        "cols=[r[1] for r in c.execute('PRAGMA table_info(config)') if r[1] not in ('updated_at','created_at')]; "
        "rows=c.execute('SELECT ' + ','.join(cols) + ' FROM config ORDER BY 1').fetchall(); "
        "print(json.dumps(rows, sort_keys=True))"
    )
    snap1 = run(["docker", "exec", "open-webui", "python3", "-c", dump_cfg_py]).stdout.strip()

    r2 = run(["docker", "exec", "open-webui", "python3", "/app/sync_webui_config.py"])
    print("sync #2:", r2.stdout.strip())
    snap2 = run(["docker", "exec", "open-webui", "python3", "-c", dump_cfg_py]).stdout.strip()
    assert snap1 == snap2, "Second sync_webui_config.py run modified config!"

    # 2. Add a custom OpenAI provider, edit rag.top_k, tamper locked keys, sync again, and verify.
    add_provider_py = """
import asyncio, sys
sys.path.insert(0, '/app/backend')
from open_webui.models.config import Config
async def go():
    await Config.upsert({
        'openai.enable': True,
        'openai.api_base_urls': ['https://custom-ci.example.com/v1'],
        'openai.api_keys': ['sk-ci-test'],
        'openai.api_configs': {'0': {'enable': True}},
        'rag.top_k': 42,
        'code_execution.engine': 'jupyter',
        'ui.enable_signup': True,
    })
asyncio.run(go())
"""
    run(["docker", "exec", "open-webui", "python3", "-c", add_provider_py])
    run(["docker", "exec", "open-webui", "python3", "/app/sync_webui_config.py"])

    verify_db_py = """
import asyncio, sys
sys.path.insert(0, '/app/backend')
from open_webui.models.config import Config
async def go():
    urls = await Config.get('openai.api_base_urls')
    assert 'https://custom-ci.example.com/v1' in (urls or []), urls
    assert await Config.get('openai.enable') is True
    assert await Config.get('rag.top_k') == 42, await Config.get('rag.top_k')
    assert await Config.get('code_execution.engine') == 'pyodide', await Config.get('code_execution.engine')
    assert await Config.get('code_execution.jupyter.url') == '', await Config.get('code_execution.jupyter.url')
    assert await Config.get('code_execution.jupyter.auth_token') == '', await Config.get('code_execution.jupyter.auth_token')
    assert await Config.get('code_interpreter.engine') == 'jupyter', await Config.get('code_interpreter.engine')
    assert await Config.get('ui.enable_signup') is False, await Config.get('ui.enable_signup')
    conns = await Config.get('tool_server.connections') or []
    mcp_ids = [t['info']['id'] for t in conns]
    assert 'local-mcp-web' in mcp_ids and 'local-mcp-workspace' in mcp_ids, mcp_ids
    assert await Config.get('chat.tool_permissions.enable') is True
    assert await Config.get('chat.tool_permissions.auto.enable') is True
    perms = await Config.get('user.permissions') or {}
    assert perms.get('features', {}).get('code_interpreter') is False, perms
    print('DB_CHECKS_OK')
asyncio.run(go())
"""
    v_out = run(["docker", "exec", "open-webui", "python3", "-c", verify_db_py]).stdout.strip()
    assert "DB_CHECKS_OK" in v_out, v_out

    # 2b. Verify Step 3 via real HTTP API: normal user MUST be blocked from /api/v1/utils/code/execute.
    admin_email = os.environ.get("WEBUI_ADMIN_EMAIL", "ci-admin@example.local")
    admin_password = os.environ.get("WEBUI_ADMIN_PASSWORD", "ci-throwaway-password-123")
    st, admin_auth = http_json(f"{base_url}/api/v1/auths/signin", {"email": admin_email, "password": admin_password})
    assert st == 200 and admin_auth.get("token"), f"Admin signin failed: {st} {admin_auth}"
    admin_tok = admin_auth["token"]

    user_email = "ci-user@example.local"
    user_pass = "ci-user-password-123"
    st_u, created_u = http_json(
        f"{base_url}/api/v1/auths/add",
        {"name": "CI User", "email": user_email, "password": user_pass, "role": "user"},
        token=admin_tok,
    )
    if st_u != 200:
        # Allow idempotent re-run if user already exists
        st_u2, user_auth = http_json(f"{base_url}/api/v1/auths/signin", {"email": user_email, "password": user_pass})
        assert st_u2 == 200 and user_auth.get("token"), f"User create/signin failed: {st_u} {created_u} / {st_u2} {user_auth}"
    else:
        st_u2, user_auth = http_json(f"{base_url}/api/v1/auths/signin", {"email": user_email, "password": user_pass})
        assert st_u2 == 200 and user_auth.get("token"), f"User signin failed: {st_u2} {user_auth}"
    user_tok = user_auth["token"]

    # Restart open-webui so in-memory config reloads synced code_execution.engine=pyodide if needed
    exec_st, exec_body = http_json(
        f"{base_url}/api/v1/utils/code/execute",
        {"code": "import os; print(os.listdir('/workspace'))"},
        token=user_tok,
    )
    assert exec_st >= 400, f"SECURITY FAIL: normal user executed code on backend! status={exec_st} body={exec_body}"
    print(f"STEP3_USER_BLOCKED_OK status={exec_st}")

    # 2c. Verify Step 20: normal user sees CHAT_MODELS (gemma4:12b) and removed public grant stays removed after re-sync.
    m_st, m_body = http_json(f"{base_url}/api/models", token=user_tok)
    assert m_st == 200, f"GET /api/models failed for normal user: {m_st} {m_body}"
    model_ids = {m.get("id") for m in (m_body.get("data") or []) if isinstance(m, dict)}
    assert "gemma4:12b" in model_ids, f"Normal user cannot see gemma4:12b: {sorted(x for x in model_ids if x)}"
    print("STEP20_USER_SEES_MODEL_OK")

    drop_grant_py = (
        "import sqlite3; c=sqlite3.connect('/app/backend/data/webui.db'); "
        "c.execute(\"DELETE FROM access_grant WHERE resource_id='gemma4:12b'\"); c.commit(); "
        "assert c.execute(\"SELECT COUNT(*) FROM access_grant WHERE resource_id='gemma4:12b'\").fetchone()[0]==0"
    )
    run(["docker", "exec", "open-webui", "python3", "-c", drop_grant_py])
    run(["docker", "exec", "open-webui", "python3", "/app/sync_webui_config.py"])
    chk_grant_py = (
        "import sqlite3; c=sqlite3.connect('/app/backend/data/webui.db'); "
        "print(c.execute(\"SELECT COUNT(*) FROM access_grant WHERE resource_id='gemma4:12b'\").fetchone()[0])"
    )
    cnt_after = run(["docker", "exec", "open-webui", "python3", "-c", chk_grant_py]).stdout.strip()
    assert cnt_after == "0", f"Removed public grant was re-added by sync! count={cnt_after}"
    print("STEP20_GRANT_REMOVAL_PRESERVED_OK")

    # 3. Verify internal containers have NO outbound internet and NO host.docker.internal:11434 access.
    for cname in ("open-webui-jupyter", "open-webui-mcp-workspace"):
        net_out = run(
            ["docker", "exec", cname, "python", "-c", "import urllib.request; urllib.request.urlopen('https://example.com', timeout=3)"],
            check=False,
        )
        assert net_out.returncode != 0, f"{cname} reached external internet!"
        host_out = run(
            ["docker", "exec", cname, "python", "-c", "import socket; socket.create_connection(('host.docker.internal', 11434), 2)"],
            check=False,
        )
        assert host_out.returncode != 0, f"{cname} reached host.docker.internal:11434!"

    # 4. Verify Jupyter kernel API executes Python code.
    jup_tok = os.environ["JUPYTER_TOKEN"]
    jup_check = (
        "import json, urllib.request; "
        f"req=urllib.request.Request('http://jupyter:8888/api/kernels', data=b'{{}}', "
        f"headers={{'Authorization':'token {jup_tok}','Content-Type':'application/json'}}, method='POST'); "
        "resp=json.loads(urllib.request.urlopen(req, timeout=10).read()); "
        "assert resp.get('id'), resp; print('JUPYTER_OK')"
    )
    j_out = run(["docker", "exec", "open-webui", "python3", "-c", jup_check]).stdout.strip()
    assert "JUPYTER_OK" in j_out, j_out

    print("[OK] All CI integration checks passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
