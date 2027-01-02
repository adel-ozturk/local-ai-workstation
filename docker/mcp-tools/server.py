import ast
import datetime
import ipaddress
import math
import operator
import os
import re
import socket
import tempfile
import urllib.parse
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import httpx
import re2
from bs4 import BeautifulSoup
from mcp.server.fastmcp import FastMCP

WORKSPACE = Path(os.environ.get("MCP_WORKSPACE", "/workspace")).resolve()

MAX_DOWNLOAD_BYTES = 2_000_000
MAX_URL_LENGTH = 2_048
MAX_QUERY_LENGTH = 512
MAX_REDIRECTS = 5
MAX_SEARCH_FILES = 2_000
MAX_SEARCH_LINE_CHARS = 4_000
MAX_LIST_ENTRIES = 200
MAX_SEARCH_HITS = 50
MAX_INT_BITS = 1_000
MAX_ROUND_DIGITS = 15
SKIP_DIRS = {".git", "__pycache__", "node_modules", ".venv"}
ALLOWED_CONTENT_PREFIXES = (
    "text/",
    "application/xhtml+xml",
    "application/xml",
    "application/json",
    "application/rss+xml",
    "application/atom+xml",
)
HTML_CONTENT_PREFIXES = ("text/html", "application/xhtml+xml")
BLOCKED_HOST_SUFFIXES = (".local", ".internal", ".lan", ".home.arpa", ".home", ".fritz.box", ".localhost")
ALLOWED_HTTP_PORTS = frozenset({80, 443, 8080, 8443})
_NAT64_WELL_KNOWN_NET = ipaddress.IPv6Network("64:ff9b::/96")
_NAT64_LOCAL_USE_NET = ipaddress.IPv6Network("64:ff9b:1::/48")


def _safe_path(rel_path: str) -> Path:
    """Resolve a path strictly inside WORKSPACE to prevent directory traversal."""
    cleaned = (rel_path or ".").lstrip("/\\")
    if "\x00" in cleaned:
        raise ValueError("Invalid null byte in path.")
    target = (WORKSPACE / cleaned).resolve()
    if target != WORKSPACE and WORKSPACE not in target.parents:
        raise ValueError(f"Access outside /workspace denied: {rel_path}")
    return target


def _validate_public_ip(ip_str: str, hostname: str) -> ipaddress.IPv4Address | ipaddress.IPv6Address:
    ip_obj = ipaddress.ip_address(ip_str.split("%", 1)[0])
    if isinstance(ip_obj, ipaddress.IPv6Address):
        if ip_obj.ipv4_mapped is not None:
            return _validate_public_ip(str(ip_obj.ipv4_mapped), hostname)
        if ip_obj in _NAT64_LOCAL_USE_NET:
            raise ValueError(f"Blocked non-public target IP (NAT64 local-use): {hostname} -> {ip_obj}")
        if ip_obj in _NAT64_WELL_KNOWN_NET:
            embedded_v4 = ipaddress.IPv4Address(int(ip_obj) & 0xFFFFFFFF)
            _validate_public_ip(str(embedded_v4), hostname)
        if ip_obj.sixtofour is not None:
            _validate_public_ip(str(ip_obj.sixtofour), hostname)
        if ip_obj.teredo is not None:
            server_v4, client_v4 = ip_obj.teredo
            _validate_public_ip(str(server_v4), hostname)
            _validate_public_ip(str(client_v4), hostname)
    if (
        not ip_obj.is_global
        or ip_obj.is_private
        or ip_obj.is_loopback
        or ip_obj.is_link_local
        or ip_obj.is_multicast
        or ip_obj.is_reserved
        or ip_obj.is_unspecified
    ):
        raise ValueError(f"Blocked non-public target IP: {hostname} -> {ip_obj}")
    return ip_obj


def _resolve_public_target(raw_url: str) -> tuple[urllib.parse.SplitResult, list[str], int]:
    """Validate URL scheme, length, credentials, hostname, and all resolved IPs; return IPv4-first pinned IP list."""
    cleaned = raw_url.strip()
    if len(cleaned) > MAX_URL_LENGTH:
        raise ValueError(f"URL exceeds maximum length of {MAX_URL_LENGTH} characters.")
    parsed = urllib.parse.urlsplit(cleaned)
    if parsed.scheme not in ("http", "https"):
        raise ValueError("Only http:// and https:// URLs are allowed.")
    if parsed.username is not None or parsed.password is not None:
        raise ValueError("URLs containing credentials are not allowed.")
    if len(parsed.query) > MAX_QUERY_LENGTH:
        raise ValueError(f"URL query string exceeds maximum length of {MAX_QUERY_LENGTH} characters.")
    hostname = (parsed.hostname or "").strip().lower().rstrip(".")
    if not hostname:
        raise ValueError("Invalid URL without hostname.")
    if hostname in ("localhost", "host.docker.internal") or hostname.endswith(BLOCKED_HOST_SUFFIXES):
        raise ValueError(f"Blocked local/internal domain: {hostname}")

    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    if port not in ALLOWED_HTTP_PORTS:
        raise ValueError(f"Blocked destination port {port}; only {sorted(ALLOWED_HTTP_PORTS)} are allowed.")

    # Reject literal non-public IPs before invoking DNS resolution.
    try:
        literal_ip = _validate_public_ip(hostname, hostname)
        return parsed, [str(literal_ip)], port
    except ValueError as exc:
        if "Blocked non-public target IP" in str(exc):
            raise

    try:
        addr_infos = socket.getaddrinfo(hostname, port, type=socket.SOCK_STREAM)
    except socket.gaierror as exc:
        raise ValueError(f"DNS resolution failed for {hostname}: {exc}") from exc

    if not addr_infos:
        raise ValueError(f"No IP address resolved for {hostname}.")

    ipv4_ips: list[str] = []
    ipv6_ips: list[str] = []
    seen: set[str] = set()
    for info in addr_infos:
        ip_obj = _validate_public_ip(info[4][0], hostname)
        ip_text = str(ip_obj)
        if ip_text in seen:
            continue
        seen.add(ip_text)
        if isinstance(ip_obj, ipaddress.IPv4Address):
            ipv4_ips.append(ip_text)
        else:
            ipv6_ips.append(ip_text)

    ordered_ips = ipv4_ips + ipv6_ips
    if not ordered_ips:
        raise ValueError(f"No public IP address resolved for {hostname}.")
    return parsed, ordered_ips, port


def _build_pinned_request(
    parsed: urllib.parse.SplitResult,
    pinned_ip: str,
    port: int,
) -> tuple[str, dict[str, str], dict[str, str]]:
    """Build an IP-pinned request URL plus Host header and TLS SNI extension."""
    hostname = (parsed.hostname or "").strip().lower().rstrip(".")
    ip_host = f"[{pinned_ip}]" if ":" in pinned_ip else pinned_ip
    default_port = 443 if parsed.scheme == "https" else 80
    path = parsed.path or "/"
    target = f"{path}?{parsed.query}" if parsed.query else path
    pinned_url = f"{parsed.scheme}://{ip_host}:{port}{target}"
    host_header = hostname if port == default_port else f"{hostname}:{port}"
    headers = {"Host": host_header}
    extensions = {"sni_hostname": hostname} if parsed.scheme == "https" else {}
    return pinned_url, headers, extensions


def get_current_datetime(timezone: str | None = None) -> dict:
    """Return the current date, time, weekday, and ISO calendar week."""
    tz_name = (timezone or os.environ.get("TZ", "UTC")).strip() or "UTC"
    try:
        tz = ZoneInfo(tz_name)
    except (ZoneInfoNotFoundError, ValueError, KeyError):
        return {"error": f"Invalid timezone: {tz_name}"}
    now = datetime.datetime.now(tz)
    iso = now.isocalendar()
    return {
        "timezone": tz_name,
        "iso": now.isoformat(timespec="seconds"),
        "date": now.strftime("%d.%m.%Y"),
        "time": now.strftime("%H:%M:%S"),
        "weekday": now.strftime("%A"),
        "calendar_week": iso.week,
        "utc": datetime.datetime.now(datetime.UTC).isoformat(timespec="seconds"),
    }


def list_workspace_files(subdir: str = ".") -> list[dict]:
    """List files and folders inside the shared /workspace directory."""
    try:
        base = _safe_path(subdir)
    except ValueError as exc:
        return [{"error": str(exc)}]
    if not base.exists() or not base.is_dir():
        return [{"error": f"Directory not found: {subdir}"}]
    entries: list[dict] = []
    for item in sorted(base.iterdir(), key=lambda p: (not p.is_dir(), p.name.lower())):
        try:
            resolved = item.resolve()
            if resolved != WORKSPACE and WORKSPACE not in resolved.parents:
                continue
            stat = resolved.stat()
        except OSError:
            continue
        if len(entries) >= MAX_LIST_ENTRIES:
            entries.append({"truncated": True, "limit": MAX_LIST_ENTRIES})
            return entries
        entries.append({
            "name": str(item.relative_to(WORKSPACE)).replace("\\", "/"),
            "type": "dir" if resolved.is_dir() else "file",
            "size_bytes": stat.st_size,
            "modified": datetime.datetime.fromtimestamp(
                stat.st_mtime, tz=datetime.UTC
            ).isoformat(timespec="seconds"),
        })
    return entries


def read_workspace_file(path: str, max_chars: int = 20000) -> str:
    """Read a text, code, CSV, JSON, or Markdown file from /workspace."""
    try:
        target = _safe_path(path)
    except ValueError as exc:
        return f"Error: {exc}"
    if not target.exists() or not target.is_file():
        return f"Error: File not found: {path}"
    max_chars = max(100, min(max_chars, 100000))
    try:
        with target.open("r", encoding="utf-8", errors="replace") as fh:
            text = fh.read(max_chars + 1)
    except OSError as exc:
        return f"Error: Could not read file: {exc}"
    if len(text) > max_chars:
        return text[:max_chars] + f"\n\n... [Truncated after {max_chars} chars]"
    return text


def write_workspace_file(path: str, content: str, overwrite: bool = False) -> dict:
    """Create or overwrite a file safely inside /workspace."""
    try:
        target = _safe_path(path)
    except ValueError as exc:
        return {"ok": False, "error": str(exc)}
    if target == WORKSPACE or target.is_dir():
        return {"ok": False, "error": f"Path is a directory: {path}"}
    if target.exists() and not overwrite:
        return {"ok": False, "error": f"File already exists (overwrite=False): {path}"}
    encoded = content.encode("utf-8")
    if len(encoded) > 10_000_000:
        return {"ok": False, "error": "File exceeds 10 MB limit."}
    try:
        WORKSPACE.mkdir(parents=True, exist_ok=True)
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp_path: str | None = None
        try:
            with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".tmp-", delete=False) as tmp:
                tmp_path = tmp.name
                tmp.write(encoded)
                tmp.flush()
            os.replace(tmp_path, target)
            tmp_path = None
        finally:
            if tmp_path is not None:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
    except OSError as exc:
        return {"ok": False, "error": f"Failed to write file: {exc}"}
    return {
        "ok": True,
        "path": str(target.relative_to(WORKSPACE)).replace("\\", "/"),
        "bytes": len(encoded),
    }


def search_workspace_files(pattern: str, subdir: str = ".", use_regex: bool = False) -> list[dict]:
    """Search text files in /workspace for a substring or linear-time RE2 regex."""
    if not pattern or len(pattern) > 120:
        return [{"error": "Pattern length must be between 1 and 120 characters."}]
    try:
        base = _safe_path(subdir)
    except ValueError as exc:
        return [{"error": str(exc)}]
    regex = None
    needle = pattern.lower()
    if use_regex:
        try:
            opts = re2.Options()
            opts.case_sensitive = False
            regex = re2.compile(pattern, options=opts)
        except re2.error as exc:
            return [{"error": f"Invalid or unsupported RE2 regex pattern: {exc}"}]

    hits: list[dict] = []
    scanned = 0
    for root, dirs, files in os.walk(base):
        dirs[:] = [d for d in sorted(dirs) if d not in SKIP_DIRS]
        for fname in sorted(files):
            if scanned >= MAX_SEARCH_FILES:
                hits.append({"truncated": True, "limit": MAX_SEARCH_FILES})
                return hits
            p = Path(root) / fname
            try:
                resolved = p.resolve()
                if resolved != WORKSPACE and WORKSPACE not in resolved.parents:
                    continue
                if not resolved.is_file() or resolved.stat().st_size > 2_000_000:
                    continue
                lines = resolved.read_text(encoding="utf-8", errors="ignore").splitlines()
            except OSError:
                continue
            scanned += 1
            for idx, line in enumerate(lines, start=1):
                candidate = line[:MAX_SEARCH_LINE_CHARS]
                matched = bool(regex.search(candidate)) if regex is not None else (needle in candidate.lower())
                if matched:
                    if len(hits) >= MAX_SEARCH_HITS:
                        hits.append({"truncated": True, "limit": MAX_SEARCH_HITS})
                        return hits
                    hits.append({
                        "file": str(resolved.relative_to(WORKSPACE)).replace("\\", "/"),
                        "line": idx,
                        "text": candidate[:200],
                    })
    return hits


def _fetch_pinned_hop(
    client: httpx.Client,
    parsed: urllib.parse.SplitResult,
    pinned_ips: list[str],
    port: int,
    current_url: str,
    max_chars: int,
) -> tuple[str | None, dict | None]:
    """Try each validated IP in order; return (redirect_url, None) or (None, result_dict)."""
    last_connect_err: Exception | None = None
    for idx, pinned_ip in enumerate(pinned_ips):
        pinned_url, req_headers, req_extensions = _build_pinned_request(parsed, pinned_ip, port)
        try:
            with client.stream(
                "GET",
                pinned_url,
                headers=req_headers,
                extensions=req_extensions,
            ) as resp:
                if resp.status_code in (301, 302, 303, 307, 308):
                    location = resp.headers.get("location")
                    if not location:
                        return None, {"error": f"Redirect ({resp.status_code}) missing Location header."}
                    return urllib.parse.urljoin(current_url, location), None

                resp.raise_for_status()
                ctype = (resp.headers.get("content-type") or "").lower().strip()
                if not ctype or not any(ctype.startswith(prefix) for prefix in ALLOWED_CONTENT_PREFIXES):
                    return None, {
                        "error": f"Unsupported or missing content type (text/HTML/XML/JSON only): {ctype or 'none'}"
                    }

                buf = bytearray()
                truncated_download = False
                for chunk in resp.iter_bytes(chunk_size=16384):
                    remaining = MAX_DOWNLOAD_BYTES - len(buf)
                    if len(chunk) > remaining:
                        buf.extend(chunk[:remaining])
                        truncated_download = True
                        break
                    buf.extend(chunk)

                encoding = resp.encoding or "utf-8"
                try:
                    decoded = buf.decode(encoding, errors="replace")
                except LookupError:
                    decoded = buf.decode("utf-8", errors="replace")
                if ctype.startswith(HTML_CONTENT_PREFIXES):
                    soup = BeautifulSoup(decoded, "html.parser")
                    for tag in soup(["script", "style", "noscript", "svg", "nav", "footer"]):
                        tag.decompose()
                    title = soup.title.string.strip() if soup.title and soup.title.string else ""
                    text = re.sub(r"\n{3,}", "\n\n", soup.get_text(separator="\n", strip=True))
                else:
                    title = ""
                    text = decoded

                return None, {
                    "url": current_url,
                    "title": title,
                    "chars": len(text),
                    "truncated_stream": truncated_download,
                    "content": text[:max_chars],
                }
        except (httpx.ConnectError, httpx.ConnectTimeout, OSError) as exc:
            last_connect_err = exc
            if idx + 1 < len(pinned_ips):
                continue
            raise

    if last_connect_err is not None:
        raise last_connect_err
    raise RuntimeError("No validated IP addresses available to connect.")


def fetch_webpage_text(url: str, max_chars: int = 12000) -> dict:
    """Fetch a public HTTP/HTTPS page with IPv4-first DNS-pinned SSRF checks and extract readable text."""
    max_chars = max(500, min(max_chars, 50000))
    current_url = url.strip()
    try:
        with httpx.Client(
            timeout=httpx.Timeout(15.0, connect=6.0),
            follow_redirects=False,
            trust_env=False,
            limits=httpx.Limits(max_keepalive_connections=0),
            headers={"User-Agent": "local-ai-workstation-mcp/1.0"},
        ) as client:
            for _ in range(MAX_REDIRECTS + 1):
                parsed, pinned_ips, port = _resolve_public_target(current_url)
                current_url = urllib.parse.urlunsplit(parsed)
                next_url, result = _fetch_pinned_hop(client, parsed, pinned_ips, port, current_url, max_chars)
                if result is not None:
                    return result
                if next_url is None:
                    return {"error": "Redirect did not produce a target URL."}
                current_url = next_url
            return {"error": f"Too many redirects (> {MAX_REDIRECTS})."}
    except ValueError as exc:
        return {"error": str(exc)}
    except (httpx.HTTPError, OSError, RuntimeError) as exc:
        return {"error": f"HTTP error: {exc}"}


_SAFE_OPS = {
    ast.Add: operator.add,
    ast.Sub: operator.sub,
    ast.Mult: operator.mul,
    ast.Div: operator.truediv,
    ast.FloorDiv: operator.floordiv,
    ast.Mod: operator.mod,
    ast.Pow: operator.pow,
    ast.UAdd: operator.pos,
    ast.USub: operator.neg,
}
def _safe_round(number: int | float, ndigits: int | None = None) -> int | float:
    if ndigits is not None:
        if isinstance(ndigits, bool) or not isinstance(ndigits, int):
            raise ValueError("round() digits must be an integer.")
        if ndigits < -MAX_ROUND_DIGITS or ndigits > MAX_ROUND_DIGITS:
            raise ValueError(f"round() digits must be between -{MAX_ROUND_DIGITS} and {MAX_ROUND_DIGITS}.")
        return round(number, ndigits)
    return round(number)


_SAFE_FUNCS = {
    "abs": abs,
    "round": _safe_round,
    "min": min,
    "max": max,
    "sqrt": math.sqrt,
    "sin": math.sin,
    "cos": math.cos,
    "tan": math.tan,
    "log": math.log,
    "log10": math.log10,
    "exp": math.exp,
    "ceil": math.ceil,
    "floor": math.floor,
}
_SAFE_CONSTS = {"pi": math.pi, "e": math.e}


def _check_number(val: int | float) -> int | float:
    if isinstance(val, (bool, complex)) or not isinstance(val, (int, float)):
        raise ValueError("Expression must evaluate to a real number.")
    if isinstance(val, int) and val.bit_length() > MAX_INT_BITS:
        raise ValueError(f"Integer value exceeds {MAX_INT_BITS}-bit limit.")
    if isinstance(val, float) and not math.isfinite(val):
        raise ValueError("Result is not finite.")
    return val


def _eval_node(node: ast.AST) -> int | float:
    if isinstance(node, ast.Constant) and isinstance(node.value, (int, float)) and not isinstance(node.value, bool):
        return _check_number(node.value)
    if isinstance(node, ast.Name) and node.id in _SAFE_CONSTS:
        return _SAFE_CONSTS[node.id]
    if isinstance(node, ast.BinOp) and type(node.op) in _SAFE_OPS:
        left = _eval_node(node.left)
        right = _eval_node(node.right)
        if isinstance(node.op, ast.Pow):
            if abs(right) > 1000:
                raise ValueError("Exponent too large.")
            if left < 0 and not float(right).is_integer():
                raise ValueError("Negative base with fractional exponent is not supported.")
            if abs(left) > 1 and right > 1:
                if isinstance(left, int) and isinstance(right, int) and right * math.log2(abs(left)) > MAX_INT_BITS:
                    raise ValueError(f"Integer exponent result exceeds {MAX_INT_BITS}-bit limit.")
                if right * math.log10(abs(left)) > 300:
                    raise ValueError("Exponent result exceeds 10^300 limit.")
        return _check_number(_SAFE_OPS[type(node.op)](left, right))
    if isinstance(node, ast.UnaryOp) and type(node.op) in _SAFE_OPS:
        return _check_number(_SAFE_OPS[type(node.op)](_eval_node(node.operand)))
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in _SAFE_FUNCS:
        if node.keywords:
            raise ValueError("Keyword arguments are not supported.")
        return _check_number(_SAFE_FUNCS[node.func.id](*[_eval_node(a) for a in node.args]))
    raise ValueError("Disallowed expression.")


def calculate_math(expression: str) -> dict:
    """Evaluate a safe math expression (for example 'sqrt(144) + 2**8 * pi')."""
    if len(expression) > 500:
        return {"error": "Expression too long (max 500 characters)."}
    try:
        tree = ast.parse(expression.strip(), mode="eval")
        result = _check_number(_eval_node(tree.body))
    except (SyntaxError, ValueError, TypeError, ZeroDivisionError, OverflowError) as exc:
        return {"error": str(exc)}
    return {"expression": expression, "result": result}


TOOLSET_TOOLS = {
    "web": (fetch_webpage_text, calculate_math, get_current_datetime),
    "workspace": (list_workspace_files, read_workspace_file, write_workspace_file, search_workspace_files),
}


def create_mcp_server(toolset: str | None = None) -> FastMCP:
    """Build a FastMCP instance exposing only the requested toolset ('web' or 'workspace')."""
    raw = (toolset if toolset is not None else os.environ.get("MCP_TOOLSET", "")).strip().lower()
    if raw not in TOOLSET_TOOLS:
        raise ValueError(f"Unknown or missing MCP_TOOLSET={raw!r}; expected one of: {', '.join(sorted(TOOLSET_TOOLS))}")
    server = FastMCP(
        name=f"Local MCP ({raw})",
        host="0.0.0.0",
        port=int(os.environ.get("MCP_PORT", "8002")),
        stateless_http=True,
    )
    for fn in TOOLSET_TOOLS[raw]:
        server.add_tool(fn)
    return server


if __name__ == "__main__":
    selected_toolset = os.environ.get("MCP_TOOLSET", "").strip().lower()
    mcp_server = create_mcp_server(selected_toolset)
    if selected_toolset == "workspace":
        WORKSPACE.mkdir(parents=True, exist_ok=True)
    mcp_server.run(transport="streamable-http")
