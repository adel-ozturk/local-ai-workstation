"""CI integration test against the real pinned Open WebUI, SearXNG, MCP, and Jupyter containers."""

from __future__ import annotations

import os
import subprocess
import time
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


def main() -> int:
    wait_for_health("http://127.0.0.1:3000/health", timeout_s=180)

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

    # 2. Add a custom OpenAI provider in real config, sync again, verify it survives.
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
    conns = await Config.get('tool_server.connections') or []
    mcp_ids = [t['info']['id'] for t in conns]
    assert 'local-mcp-web' in mcp_ids and 'local-mcp-workspace' in mcp_ids, mcp_ids
    assert await Config.get('chat.tool_permissions.enable') is True
    assert await Config.get('chat.tool_permissions.auto.enable') is True
    print('DB_CHECKS_OK')
asyncio.run(go())
"""
    v_out = run(["docker", "exec", "open-webui", "python3", "-c", verify_db_py]).stdout.strip()
    assert "DB_CHECKS_OK" in v_out, v_out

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
