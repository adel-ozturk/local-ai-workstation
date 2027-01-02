import json
import socket
import time
from pathlib import Path

import httpx
import pytest
from conftest import load_project_module


@pytest.fixture
def mcp_mod(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("MCP_WORKSPACE", str(tmp_path))
    mod = load_project_module("mcp_tools_server_test", "docker/mcp-tools/server.py")
    mod.WORKSPACE = tmp_path.resolve()
    return mod


def test_import_does_not_create_workspace_dir(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    nonexistent = tmp_path / "never_created_on_import"
    monkeypatch.setenv("MCP_WORKSPACE", str(nonexistent))
    load_project_module("mcp_tools_import_side_effect_test", "docker/mcp-tools/server.py")
    assert not nonexistent.exists()


def test_safe_path_allows_nested_file(mcp_mod, tmp_path: Path):
    target = mcp_mod._safe_path("notes/todo.txt")
    assert target == (tmp_path / "notes" / "todo.txt").resolve()


@pytest.mark.parametrize(
    "bad_path",
    [
        "../secret.txt",
        "subdir/../../etc/passwd",
        "foo\x00bar.txt",
    ],
)
def test_safe_path_rejects_traversal_and_null_byte(mcp_mod, bad_path: str):
    with pytest.raises(ValueError):
        mcp_mod._safe_path(bad_path)


def test_safe_path_rejects_symlink_escape(mcp_mod, tmp_path: Path):
    outside_dir = tmp_path.parent / "outside_target_for_symlink_test"
    outside_dir.mkdir(exist_ok=True)
    outside_file = outside_dir / "escape.txt"
    outside_file.write_text("nope", encoding="utf-8")
    link_path = tmp_path / "escape_link.txt"
    try:
        link_path.symlink_to(outside_file)
    except OSError:
        pytest.skip("Symlink creation requires elevated privileges on this Windows host")
    try:
        with pytest.raises(ValueError):
            mcp_mod._safe_path("escape_link.txt")
    finally:
        link_path.unlink(missing_ok=True)
        outside_file.unlink(missing_ok=True)
        outside_dir.rmdir()


@pytest.mark.parametrize(
    "url",
    [
        "file:///etc/passwd",
        "ftp://example.com/file",
        "http://localhost/admin",
        "http://host.docker.internal:11434/api/tags",
        "http://printer.local/",
        "http://service.internal/",
        "http://router.home.arpa/",
        "http://127.0.0.1/",
        "http://10.0.0.1/",
        "http://172.16.0.1/",
        "http://192.168.1.1/",
        "http://169.254.169.254/latest/meta-data/",
        "http://[::1]/",
        "http://[::ffff:127.0.0.1]/",
        "http://[64:ff9b::7f00:1]/",
        "http://[64:ff9b::0a00:0001]/",
        "http://[64:ff9b:1::7f00:1]/",
        "http://[2002:7f00:0001::1]/",
        "http://user:pass@example.com/",
        "https://example.com/" + ("a" * 2050),
        "https://example.com/search?q=" + ("x" * 520),
    ],
)
def test_resolve_public_target_blocks_non_public_urls(mcp_mod, url: str):
    with pytest.raises(ValueError):
        mcp_mod._resolve_public_target(url)


def test_mcp_toolset_split_and_unknown_rejection(mcp_mod):
    import asyncio

    web_server = mcp_mod.create_mcp_server("web")
    web_tools = {t.name for t in asyncio.run(web_server.list_tools())}
    assert web_tools == {"fetch_webpage_text", "calculate_math", "get_current_datetime"}

    ws_server = mcp_mod.create_mcp_server("workspace")
    ws_tools = {t.name for t in asyncio.run(ws_server.list_tools())}
    assert ws_tools == {"list_workspace_files", "read_workspace_file", "write_workspace_file", "search_workspace_files"}

    with pytest.raises(ValueError, match="MCP_TOOLSET"):
        mcp_mod.create_mcp_server("unknown")
    with pytest.raises(ValueError, match="MCP_TOOLSET"):
        mcp_mod.create_mcp_server("")


def test_calculate_math_blocks_round_dos_and_intermediate_bigints(mcp_mod):
    t0 = time.monotonic()
    res = mcp_mod.calculate_math("round(1, -10**9)")
    elapsed = time.monotonic() - t0
    assert "error" in res
    assert elapsed < 0.1

    assert "error" in mcp_mod.calculate_math("round(1.23, 16)")
    assert "error" in mcp_mod.calculate_math("round(1.23, -16)")
    assert mcp_mod.calculate_math("round(3.14159, 2)")["result"] == 3.14
    assert "error" in mcp_mod.calculate_math("(2**600 * 2**600) // (2**600)")


def test_resolve_public_target_prefers_ipv4_on_dual_stack(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    def fake_getaddrinfo(host, port, type=0):
        assert host == "example.com"
        return [
            (socket.AF_INET6, socket.SOCK_STREAM, 6, "", ("2606:2800:220:1:248:1893:25c8:1946", port, 0, 0)),
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port)),
        ]

    monkeypatch.setattr(mcp_mod.socket, "getaddrinfo", fake_getaddrinfo)
    parsed, pinned_ips, port = mcp_mod._resolve_public_target("https://example.com/docs?q=1")
    assert parsed.hostname == "example.com"
    assert pinned_ips == ["93.184.216.34", "2606:2800:220:1:248:1893:25c8:1946"]
    assert port == 443


def test_resolve_public_target_rejects_mixed_public_and_private_dns(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    def fake_getaddrinfo(host, port, type=0):
        return [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port)),
            (socket.AF_INET6, socket.SOCK_STREAM, 6, "", ("::1", port, 0, 0)),
        ]

    monkeypatch.setattr(mcp_mod.socket, "getaddrinfo", fake_getaddrinfo)
    with pytest.raises(ValueError, match="Blocked non-public target IP"):
        mcp_mod._resolve_public_target("https://rebind.example.com/")


def test_fetch_webpage_text_pins_ipv4_first_and_falls_back_on_connect_error(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    seen: list[dict] = []

    def fake_getaddrinfo(host, port, type=0):
        return [
            (socket.AF_INET6, socket.SOCK_STREAM, 6, "", ("2606:2800:220:1:248:1893:25c8:1946", port, 0, 0)),
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port)),
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.35", port)),
        ]

    class FakeStreamResp:
        def __init__(self, status_code: int, headers: dict[str, str], chunks: list[bytes]):
            self.status_code = status_code
            self.headers = headers
            self._chunks = chunks
            self.encoding = "utf-8"

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def raise_for_status(self):
            if self.status_code >= 400:
                raise httpx.HTTPStatusError("err", request=None, response=None)  # type: ignore[arg-type]

        def iter_bytes(self, chunk_size: int = 16384):
            yield from self._chunks

    class FakeClient:
        def __init__(self, **kwargs):
            seen.append({"init": kwargs})

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def stream(self, method, url, headers=None, extensions=None):
            seen.append({"method": method, "url": url, "headers": headers, "extensions": extensions})
            if "93.184.216.34" in url:
                raise httpx.ConnectError("simulated first-IP failure")
            html = b"<html><head><title>Hi</title></head><body><script>bad()</script><p>Hello world</p></body></html>"
            return FakeStreamResp(200, {"content-type": "text/html; charset=utf-8"}, [html])

    monkeypatch.setattr(mcp_mod.socket, "getaddrinfo", fake_getaddrinfo)
    monkeypatch.setattr(mcp_mod.httpx, "Client", FakeClient)

    result = mcp_mod.fetch_webpage_text("https://example.com/page?a=1")
    assert result["url"] == "https://example.com/page?a=1"
    assert result["title"] == "Hi"
    assert "Hello world" in result["content"]
    assert "bad()" not in result["content"]
    assert seen[0]["init"]["trust_env"] is False
    assert seen[0]["init"]["follow_redirects"] is False
    assert seen[0]["init"]["limits"].max_keepalive_connections == 0
    assert seen[1]["url"] == "https://93.184.216.34:443/page?a=1"
    assert seen[2]["url"] == "https://93.184.216.35:443/page?a=1"
    assert seen[2]["headers"]["Host"] == "example.com"
    assert seen[2]["extensions"]["sni_hostname"] == "example.com"


def test_fetch_webpage_text_preserves_non_html_content(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    def fake_getaddrinfo(host, port, type=0):
        return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))]

    responses = [
        (200, {"content-type": "text/plain; charset=utf-8"}, [b"#include <vector>\nstd::vector<int> v;"]),
        (200, {"content-type": "application/json"}, [b'{"expr": "a < b && c > d", "tag": "<vector>"}']),
    ]

    class FakeStreamResp:
        def __init__(self, status_code, headers, chunks):
            self.status_code = status_code
            self.headers = headers
            self._chunks = chunks
            self.encoding = "utf-8"

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def raise_for_status(self):
            pass

        def iter_bytes(self, chunk_size: int = 16384):
            yield from self._chunks

    class FakeClient:
        def __init__(self, **kwargs):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def stream(self, method, url, headers=None, extensions=None):
            return FakeStreamResp(*responses.pop(0))

    monkeypatch.setattr(mcp_mod.socket, "getaddrinfo", fake_getaddrinfo)
    monkeypatch.setattr(mcp_mod.httpx, "Client", FakeClient)

    plain = mcp_mod.fetch_webpage_text("https://example.com/code.cpp")
    assert "#include <vector>" in plain["content"]
    assert "std::vector<int> v;" in plain["content"]
    assert plain["title"] == ""

    js = mcp_mod.fetch_webpage_text("https://example.com/data.json")
    assert json.loads(js["content"]) == {"expr": "a < b && c > d", "tag": "<vector>"}


def test_fetch_webpage_text_blocks_redirect_to_private_ip(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    def fake_getaddrinfo(host, port, type=0):
        if host == "public.example":
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))]
        return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("192.168.1.5", port))]

    class FakeStreamResp:
        status_code = 302
        headers = {"location": "http://internal.example/secret"}
        encoding = "utf-8"

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

    class FakeClient:
        def __init__(self, **kwargs):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def stream(self, method, url, headers=None, extensions=None):
            return FakeStreamResp()

    monkeypatch.setattr(mcp_mod.socket, "getaddrinfo", fake_getaddrinfo)
    monkeypatch.setattr(mcp_mod.httpx, "Client", FakeClient)

    result = mcp_mod.fetch_webpage_text("http://public.example/")
    assert "error" in result
    assert "Blocked non-public target IP" in result["error"]


def test_fetch_webpage_text_rejects_missing_or_binary_content_type_and_truncates(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    def fake_getaddrinfo(host, port, type=0):
        return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))]

    responses = [
        (200, {}, [b"no content-type"]),
        (200, {"content-type": "application/octet-stream"}, [b"binary"]),
        (200, {"content-type": "text/plain"}, [b"A" * 50, b"B" * 50]),
    ]

    class FakeStreamResp:
        def __init__(self, status_code, headers, chunks):
            self.status_code = status_code
            self.headers = headers
            self._chunks = chunks
            self.encoding = "utf-8"

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def raise_for_status(self):
            pass

        def iter_bytes(self, chunk_size: int = 16384):
            yield from self._chunks

    class FakeClient:
        def __init__(self, **kwargs):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def stream(self, method, url, headers=None, extensions=None):
            return FakeStreamResp(*responses.pop(0))

    monkeypatch.setattr(mcp_mod.socket, "getaddrinfo", fake_getaddrinfo)
    monkeypatch.setattr(mcp_mod.httpx, "Client", FakeClient)
    monkeypatch.setattr(mcp_mod, "MAX_DOWNLOAD_BYTES", 60)

    missing_ct = mcp_mod.fetch_webpage_text("https://example.com/no-ct")
    assert "Unsupported or missing content type" in missing_ct["error"]

    bin_result = mcp_mod.fetch_webpage_text("https://example.com/file.bin")
    assert "Unsupported or missing content type" in bin_result["error"]

    trunc_result = mcp_mod.fetch_webpage_text("https://example.com/large.txt")
    assert trunc_result["truncated_stream"] is True
    assert trunc_result["chars"] == 60


def test_calculate_math_valid_and_json_safe_errors(mcp_mod):
    assert mcp_mod.calculate_math("sqrt(144) + 2**3")["result"] == 20.0
    for expr in (
        "2**9999",
        "999999**1000",
        "1000000**1000",
        "(-2)**0.5",
        "(-1)**0.5",
        "round(1.234, ndigits=2)",
        "__import__('os').system('id')",
        "1/0",
        "2 + * 3",
    ):
        res = mcp_mod.calculate_math(expr)
        assert "error" in res
        assert isinstance(json.dumps(res), str)


def test_get_current_datetime_handles_invalid_timezone(mcp_mod):
    ok = mcp_mod.get_current_datetime("UTC")
    assert ok["timezone"] == "UTC"
    bad = mcp_mod.get_current_datetime("Mars/Olympus")
    assert "error" in bad


def test_workspace_crud_and_re2_linear_time_safety(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    written = mcp_mod.write_workspace_file("dir/hello.txt", "alpha foo 2026-12-25 abcd\nbeta bar aaa needle\n")
    assert written["ok"] is True
    assert written["path"] == "dir/hello.txt"

    # Writing to workspace root or an existing directory must return a structured error, not raise.
    assert mcp_mod.write_workspace_file(".", "data")["ok"] is False
    assert mcp_mod.write_workspace_file("dir", "data")["ok"] is False

    blocked = mcp_mod.write_workspace_file("dir/hello.txt", "new")
    assert blocked["ok"] is False
    allowed = mcp_mod.write_workspace_file("dir/hello.txt", "alpha foo 2026-12-25 abcd\nbeta bar aaa needle\n", overwrite=True)
    assert allowed["ok"] is True

    assert "beta bar" in mcp_mod.read_workspace_file("dir/hello.txt")
    entries = mcp_mod.list_workspace_files("dir")
    assert entries[0]["name"] == "dir/hello.txt"
    assert entries[0]["modified"].endswith("+00:00")

    hits = mcp_mod.search_workspace_files("needle")
    assert hits == [{"file": "dir/hello.txt", "line": 2, "text": "beta bar aaa needle"}]

    # Normal regexes (including groups at end-of-string, (?...) headers, and lazy quantifiers) work in RE2.
    for good_regex in (r"(foo|bar)", r"(a+)", r"(?:foo)+", r"(?P<name>\w+)", r"\d{4}-\d{2}-\d{2}", r"a+?b+?c+?d+?"):
        ok_hits = mcp_mod.search_workspace_files(good_regex, use_regex=True)
        assert ok_hits and "error" not in ok_hits[0], f"Safe regex rejected: {good_regex} -> {ok_hits}"

    # RE2 rejects backreferences (which cannot be matched in linear time).
    for bad_regex in (r"(.+)\1+$", r"(?P<x>.+)(?P=x)+"):
        res = mcp_mod.search_workspace_files(bad_regex, use_regex=True)
        assert "error" in res[0], f"Backreference not rejected by RE2: {bad_regex}"

    # Polynomial/exponential ReDoS patterns execute in guaranteed O(N) time under RE2.
    mcp_mod.write_workspace_file("dir/long.txt", ("a" * 4000) + "\n")
    start = time.monotonic()
    for redos in ("(a+)+z", "a*a*a*a*a*a*z", ".*.*.*.*.*z"):
        res = mcp_mod.search_workspace_files(redos, use_regex=True)
        assert res == []
    assert (time.monotonic() - start) < 0.2

    # Unreadable file (OSError) returns an Error string instead of raising.
    def fail_open(*args, **kwargs):
        raise OSError("permission denied")

    monkeypatch.setattr(Path, "open", fail_open)
    assert mcp_mod.read_workspace_file("dir/hello.txt").startswith("Error:")


def test_write_workspace_file_atomic_overwrite_preserves_original_on_error(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    assert mcp_mod.write_workspace_file("atomic.txt", "original-content")["ok"] is True

    def fail_replace(src, dst):
        raise OSError("simulated disk error")

    monkeypatch.setattr(mcp_mod.os, "replace", fail_replace)
    res = mcp_mod.write_workspace_file("atomic.txt", "corrupted-new", overwrite=True)
    assert res["ok"] is False
    assert mcp_mod.read_workspace_file("atomic.txt") == "original-content"
    leftover_tmps = list(mcp_mod.WORKSPACE.glob(".tmp-*"))
    assert leftover_tmps == []


def test_resolve_public_target_blocks_non_http_ports_and_fritz_suffix(mcp_mod):
    with pytest.raises(ValueError, match="Blocked destination port"):
        mcp_mod._resolve_public_target("https://example.com:22/")
    fritz_url = "https://" + "router" + ".fritz.box/"
    with pytest.raises(ValueError, match="Blocked local/internal domain"):
        mcp_mod._resolve_public_target(fritz_url)
    with pytest.raises(ValueError, match="Blocked local/internal domain"):
        mcp_mod._resolve_public_target("http://app.localhost/")


def test_get_current_datetime_respects_tz_env_and_pinned_request_builds_valid_httpx_request(mcp_mod, monkeypatch):
    monkeypatch.setenv("TZ", "UTC")
    dt = mcp_mod.get_current_datetime()
    assert dt["timezone"] == "UTC"

    import urllib.parse

    parsed = urllib.parse.urlsplit("https://example.com/docs?q=1")
    pinned_url, headers, extensions = mcp_mod._build_pinned_request(parsed, "93.184.216.34", 443)
    req = httpx.Request("GET", pinned_url, headers=headers, extensions=extensions)
    assert req.headers["host"] == "example.com"
    assert req.extensions["sni_hostname"] == "example.com"


def test_fetch_webpage_text_handles_unknown_charset(mcp_mod, monkeypatch: pytest.MonkeyPatch):
    def fake_getaddrinfo(host, port, type=0):
        return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))]

    class FakeStreamResp:
        status_code = 200
        headers = {"content-type": "text/plain; charset=utf8mb4"}
        encoding = "utf8mb4"

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def raise_for_status(self):
            return None

        def iter_bytes(self, chunk_size: int = 16384):
            yield b"Hello safe fallback"

    class FakeClient:
        def __init__(self, **kwargs):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def stream(self, method, url, headers=None, extensions=None):
            return FakeStreamResp()

    monkeypatch.setattr(mcp_mod.socket, "getaddrinfo", fake_getaddrinfo)
    monkeypatch.setattr(mcp_mod.httpx, "Client", FakeClient)

    result = mcp_mod.fetch_webpage_text("https://example.com/bad-charset.txt")
    assert result["content"] == "Hello safe fallback"
