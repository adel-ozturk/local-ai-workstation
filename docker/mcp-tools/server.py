import ast
import datetime
import ipaddress
import math
import operator
import os
import re
import socket
import urllib.parse
from pathlib import Path
from zoneinfo import ZoneInfo

import httpx
from bs4 import BeautifulSoup
from mcp.server.fastmcp import FastMCP

WORKSPACE = Path(os.environ.get("MCP_WORKSPACE", "/workspace")).resolve()
WORKSPACE.mkdir(parents=True, exist_ok=True)

MAX_DOWNLOAD_BYTES = 2_000_000
MAX_REDIRECTS = 5
ALLOWED_CONTENT_PREFIXES = (
    "text/",
    "application/xhtml+xml",
    "application/xml",
    "application/json",
    "application/rss+xml",
    "application/atom+xml",
)
NESTED_QUANTIFIER_RE = re.compile(r"\([^)]*[+*][^)]*\)[+*?{]")

mcp = FastMCP(
    name="Local Workspace & Utility MCP",
    host="0.0.0.0",
    port=8002,
    stateless_http=True,
)


def _safe_path(rel_path: str) -> Path:
    """Resolve a path strictly inside WORKSPACE to prevent directory traversal."""
    cleaned = (rel_path or ".").lstrip("/\\")
    target = (WORKSPACE / cleaned).resolve()
    if target != WORKSPACE and WORKSPACE not in target.parents:
        raise ValueError(f"Zugriff ausserhalb von /workspace verweigert: {rel_path}")
    return target


def _assert_public_url(raw_url: str) -> str:
    """Validate URL scheme, hostname, and ALL DNS-resolved IPs (anti-SSRF & anti-redirect-bypass)."""
    parsed = urllib.parse.urlsplit(raw_url.strip())
    if parsed.scheme not in ("http", "https"):
        raise ValueError("Nur http:// und https:// URLs erlaubt.")
    hostname = (parsed.hostname or "").strip().lower().rstrip(".")
    if not hostname:
        raise ValueError("Ungueltige URL ohne Hostnamen.")
    if hostname in ("localhost", "host.docker.internal") or hostname.endswith((".local", ".internal", ".lan", ".fritz.box")):
        raise ValueError(f"Lokale/interne Domain blockiert: {hostname}")

    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    try:
        addr_infos = socket.getaddrinfo(hostname, port, type=socket.SOCK_STREAM)
    except socket.gaierror as exc:
        raise ValueError(f"DNS-Aufloesung fehlgeschlagen fuer {hostname}: {exc}") from exc

    if not addr_infos:
        raise ValueError(f"Keine IP-Adresse fuer {hostname} gefunden.")

    for info in addr_infos:
        ip_str = info[4][0].split("%", 1)[0]
        ip_obj = ipaddress.ip_address(ip_str)
        if isinstance(ip_obj, ipaddress.IPv6Address) and ip_obj.ipv4_mapped is not None:
            ip_obj = ip_obj.ipv4_mapped
        if (
            not ip_obj.is_global
            or ip_obj.is_private
            or ip_obj.is_loopback
            or ip_obj.is_link_local
            or ip_obj.is_multicast
            or ip_obj.is_reserved
            or ip_obj.is_unspecified
        ):
            raise ValueError(f"Nicht-oeffentliche Ziel-IP aus Sicherheitsgruenden blockiert: {hostname} -> {ip_obj}")

    return urllib.parse.urlunsplit(parsed)


@mcp.tool()
def get_current_datetime(timezone: str = "Europe/Berlin") -> dict:
    """Gibt das aktuelle Datum, die genaue Uhrzeit, den Wochentag und die Kalenderwoche zurueck."""
    tz = ZoneInfo(timezone)
    now = datetime.datetime.now(tz)
    iso = now.isocalendar()
    return {
        "timezone": timezone,
        "iso": now.isoformat(timespec="seconds"),
        "date": now.strftime("%d.%m.%Y"),
        "time": now.strftime("%H:%M:%S"),
        "weekday": now.strftime("%A"),
        "calendar_week": iso.week,
        "utc": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
    }


@mcp.tool()
def list_workspace_files(subdir: str = ".") -> list[dict]:
    """Listet Dateien und Ordner im gemeinsamen KI-Workspace (D:\\AI\\workspace) auf."""
    base = _safe_path(subdir)
    if not base.exists() or not base.is_dir():
        return [{"error": f"Ordner nicht gefunden: {subdir}"}]
    entries = []
    for item in sorted(base.iterdir(), key=lambda p: (not p.is_dir(), p.name.lower())):
        stat = item.stat()
        entries.append({
            "name": str(item.relative_to(WORKSPACE)).replace("\\", "/"),
            "type": "dir" if item.is_dir() else "file",
            "size_bytes": stat.st_size,
            "modified": datetime.datetime.fromtimestamp(stat.st_mtime, tz=ZoneInfo("Europe/Berlin")).isoformat(timespec="seconds"),
        })
    return entries[:200]


@mcp.tool()
def read_workspace_file(path: str, max_chars: int = 20000) -> str:
    """Liest eine Text-, Code-, CSV-, JSON- oder Markdown-Datei aus D:\\AI\\workspace."""
    target = _safe_path(path)
    if not target.exists() or not target.is_file():
        return f"Fehler: Datei nicht gefunden: {path}"
    max_chars = max(100, min(max_chars, 100000))
    with target.open("r", encoding="utf-8", errors="replace") as fh:
        text = fh.read(max_chars + 1)
    if len(text) > max_chars:
        return text[:max_chars] + f"\n\n... [Gekuerzt nach {max_chars} Zeichen]"
    return text


@mcp.tool()
def write_workspace_file(path: str, content: str, overwrite: bool = True) -> dict:
    """Erstellt oder speichert eine Datei sicher im gemeinsamen KI-Workspace (D:\\AI\\workspace)."""
    target = _safe_path(path)
    if target.exists() and not overwrite:
        return {"ok": False, "error": f"Datei existiert bereits (overwrite=False): {path}"}
    encoded = content.encode("utf-8")
    if len(encoded) > 10_000_000:
        return {"ok": False, "error": "Datei groesser als 10 MB Limit."}
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(encoded)
    return {
        "ok": True,
        "path": str(target.relative_to(WORKSPACE)).replace("\\", "/"),
        "bytes": len(encoded),
    }


@mcp.tool()
def search_workspace_files(pattern: str, subdir: str = ".", use_regex: bool = False) -> list[dict]:
    """Durchsucht Textdateien im KI-Workspace (D:\\AI\\workspace) sicher nach einem Suchbegriff (optional Regex)."""
    if not pattern or len(pattern) > 120:
        return [{"error": "Suchmuster muss zwischen 1 und 120 Zeichen lang sein."}]
    base = _safe_path(subdir)
    regex = None
    needle = pattern.lower()
    if use_regex:
        if NESTED_QUANTIFIER_RE.search(pattern):
            return [{"error": "Unsicheres verschachteltes Regex-Quantifier-Muster abgelehnt (ReDoS-Schutz)."}]
        try:
            regex = re.compile(pattern, re.IGNORECASE)
        except re.error as exc:
            return [{"error": f"Ungueltiges Regex-Muster: {exc}"}]

    hits: list[dict] = []
    for p in base.rglob("*"):
        if not p.is_file() or p.stat().st_size > 2_000_000:
            continue
        try:
            lines = p.read_text(encoding="utf-8", errors="ignore").splitlines()
        except Exception:
            continue
        for idx, line in enumerate(lines, start=1):
            matched = bool(regex.search(line)) if regex is not None else (needle in line.lower())
            if matched:
                hits.append({
                    "file": str(p.relative_to(WORKSPACE)).replace("\\", "/"),
                    "line": idx,
                    "text": line[:200],
                })
                if len(hits) >= 50:
                    return hits
    return hits


@mcp.tool()
def fetch_webpage_text(url: str, max_chars: int = 12000) -> dict:
    """Laedt eine oeffentliche HTTP/HTTPS-Webseite mit striktem DNS/IP-SSRF-Schutz und extrahiert den Haupttext."""
    max_chars = max(500, min(max_chars, 50000))
    current_url = url
    try:
        with httpx.Client(
            timeout=httpx.Timeout(15.0, connect=6.0),
            follow_redirects=False,
            headers={"User-Agent": "LocalAI-MCP/1.1"},
        ) as client:
            for _ in range(MAX_REDIRECTS + 1):
                current_url = _assert_public_url(current_url)
                with client.stream("GET", current_url) as resp:
                    if resp.status_code in (301, 302, 303, 307, 308):
                        location = resp.headers.get("location")
                        if not location:
                            return {"error": f"Redirect ({resp.status_code}) ohne Zieladresse."}
                        current_url = urllib.parse.urljoin(current_url, location)
                        continue

                    resp.raise_for_status()
                    ctype = (resp.headers.get("content-type") or "").lower().strip()
                    if ctype and not any(ctype.startswith(prefix) for prefix in ALLOWED_CONTENT_PREFIXES):
                        return {"error": f"Inhaltstyp nicht unterstuetzt (nur Text/HTML/XML/JSON): {ctype}"}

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
                    raw_html = buf.decode(encoding, errors="replace")
                    soup = BeautifulSoup(raw_html, "html.parser")
                    for tag in soup(["script", "style", "noscript", "svg", "nav", "footer"]):
                        tag.decompose()
                    title = soup.title.string.strip() if soup.title and soup.title.string else ""
                    text = re.sub(r"\n{3,}", "\n\n", soup.get_text(separator="\n", strip=True))
                    return {
                        "url": current_url,
                        "title": title,
                        "chars": len(text),
                        "truncated_stream": truncated_download,
                        "content": text[:max_chars],
                    }
            return {"error": f"Zu viele Redirects (> {MAX_REDIRECTS})."}
    except ValueError as exc:
        return {"error": str(exc)}
    except httpx.HTTPError as exc:
        return {"error": f"HTTP-Fehler: {exc}"}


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
_SAFE_FUNCS = {
    "abs": abs, "round": round, "min": min, "max": max,
    "sqrt": math.sqrt, "sin": math.sin, "cos": math.cos, "tan": math.tan,
    "log": math.log, "log10": math.log10, "exp": math.exp, "ceil": math.ceil, "floor": math.floor,
}
_SAFE_CONSTS = {"pi": math.pi, "e": math.e}


def _eval_node(node):
    if isinstance(node, ast.Constant) and isinstance(node.value, (int, float)) and not isinstance(node.value, bool):
        return node.value
    if isinstance(node, ast.Name) and node.id in _SAFE_CONSTS:
        return _SAFE_CONSTS[node.id]
    if isinstance(node, ast.BinOp) and type(node.op) in _SAFE_OPS:
        left = _eval_node(node.left)
        right = _eval_node(node.right)
        if isinstance(node.op, ast.Pow):
            if abs(right) > 1000 or (abs(left) > 1_000_000 and abs(right) > 12):
                raise ValueError("Exponent zu gross (CPU/RAM-Schutz).")
        return _SAFE_OPS[type(node.op)](left, right)
    if isinstance(node, ast.UnaryOp) and type(node.op) in _SAFE_OPS:
        return _SAFE_OPS[type(node.op)](_eval_node(node.operand))
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in _SAFE_FUNCS:
        return _SAFE_FUNCS[node.func.id](*[_eval_node(a) for a in node.args])
    raise ValueError("Nicht erlaubter Ausdruck")


@mcp.tool()
def calculate_math(expression: str) -> dict:
    """Berechnet einen mathematischen Ausdruck exakt (z.B. 'sqrt(144) + 2**8 * pi')."""
    if len(expression) > 500:
        return {"error": "Ausdruck zu lang (max. 500 Zeichen)."}
    tree = ast.parse(expression.strip(), mode="eval")
    result = _eval_node(tree.body)
    return {"expression": expression, "result": result}


if __name__ == "__main__":
    mcp.run(transport="streamable-http")
