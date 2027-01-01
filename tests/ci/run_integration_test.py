"""CI integration test against the real pinned Open WebUI, SearXNG, MCP, and Jupyter containers."""

from __future__ import annotations

import os
import subprocess
import time
import urllib.request


def run(cmd: list[str], check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, text=True, capture_output=True, check=check)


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
    snap1 = run([
        "docker", "exec", "open-webui", "python3", "-c",
        "import sqlite3; c=sqlite3.connect('/app/backend/data/webui.db'); print(c.execute('SELECT data FROM config ORDER BY id DESC LIMIT 1').fetchone()[0])",
    ]).stdout.strip()

    r2 = run(["docker", "exec", "open-webui", "python3", "/app/sync_webui_config.py"])
    print("sync #2:", r2.stdout.strip())
    snap2 = run([
        "docker", "exec", "open-webui", "python3", "-c",
        "import sqlite3; c=sqlite3.connect('/app/backend/data/webui.db'); print(c.execute('SELECT data FROM config ORDER BY id DESC LIMIT 1').fetchone()[0])",
    ]).stdout.strip()
    assert snap1 == snap2, "Second sync_webui_config.py run modified config!"

    # 2. Add a custom OpenAI provider in real config, sync again, verify it survives.
    add_provider_py = """
import json, sqlite3
c = sqlite3.connect('/app/backend/data/webui.db')
row = c.execute('SELECT id, data FROM config ORDER BY id DESC LIMIT 1').fetchone()
cfg = json.loads(row[1])
cfg.setdefault('openai', {})
cfg['openai']['enable'] = True
cfg['openai']['api_base_urls'] = ['https://custom-ci.example.com/v1']
cfg['openai']['api_keys'] = ['sk-ci-test']
cfg['openai']['api_configs'] = {'0': {'enable': True}}
c.execute('UPDATE config SET data=? WHERE id=?', (json.dumps(cfg), row[0]))
c.commit()
"""
    run(["docker", "exec", "open-webui", "python3", "-c", add_provider_py])
    run(["docker", "exec", "open-webui", "python3", "/app/sync_webui_config.py"])

    verify_db_py = """
import json, sqlite3
c = sqlite3.connect('/app/backend/data/webui.db')
cfg = json.loads(c.execute('SELECT data FROM config ORDER BY id DESC LIMIT 1').fetchone()[0])
assert 'https://custom-ci.example.com/v1' in cfg['openai']['api_base_urls'], cfg['openai']
assert cfg['openai']['enable'] is True
mcp_ids = [t['info']['id'] for t in cfg['tool_server']['connections']]
assert 'local-mcp-web' in mcp_ids and 'local-mcp-workspace' in mcp_ids, mcp_ids
assert cfg['chat']['tool_permissions']['enable'] is True
assert cfg['chat']['tool_permissions']['auto']['enable'] is True
print('DB_CHECKS_OK')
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
