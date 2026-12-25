#!/usr/bin/env python3
"""fsrouter in Python: a directory tree is the route table. The behavior is defined by spec/PROTOCOL.md,
and that of the MCP support by spec/MCP.md: section numbers that start with "MCP" refer to it."""
import base64
import binascii
import io
import json
import math
import mimetypes
import os
import re
import select
import signal
import socket
import stat
import subprocess
import sys
import threading
import time
import urllib.parse
from dataclasses import dataclass, field
from email.message import Message
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from socketserver import TCPServer
from pathlib import Path
from typing import Any, Optional

SINGLE_USER = "fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in."
HTTP_METHODS = {"GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"}
SHUTDOWN_SECONDS = 5


@dataclass
class Node:
    literal: dict[str, "Node"] = field(default_factory=dict)
    param: Optional["Node"] = None
    param_name: str = ""
    handlers: dict[str, Path] = field(default_factory=dict)
    implicit_handler: Optional[Path] = None

    def match(self, segs: list[str]) -> tuple[Optional["Node"], Optional[dict[str, str]]]:
        params: dict[str, str] = {}
        cur = self
        for seg in segs:
            if seg in cur.literal:
                cur = cur.literal[seg]
            elif cur.param is not None:
                params[cur.param.param_name] = seg
                cur = cur.param
            else:
                return None, None
        return cur, params

    def handler_for(self, method: str) -> Optional[Path]:
        return self.handlers.get(method) or self.implicit_handler


@dataclass
class App:
    """What requests need to know, however they arrive."""

    root: Node
    command_timeout: int
    listen_addr: str
    route_dir_abs: Path
    children: set = field(default_factory=set)
    mcp_lock: threading.Lock = field(default_factory=threading.Lock)
    mcp_problems: set[str] = field(default_factory=set)


class FsrouterServer(ThreadingHTTPServer):
    def server_bind(self) -> None:
        # HTTPServer also looks up the name of its own address, which nothing here uses and which can take
        # longer than a client waits.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

    daemon_threads = True

    def __init__(self, server_address: tuple[str, int], handler_class, app: App):
        super().__init__(server_address, handler_class)
        self.app = app


class Handler(BaseHTTPRequestHandler):
    server: FsrouterServer
    # Only MCP calls can be cancelled.
    cancellation: Optional["Cancellation"] = None

    def setup(self):
        super().setup()
        self.app = self.server.app

    def do_GET(self):
        self.handle_method()

    def do_HEAD(self):
        self.handle_method()

    def do_POST(self):
        self.handle_method()

    def do_PUT(self):
        self.handle_method()

    def do_DELETE(self):
        self.handle_method()

    def do_PATCH(self):
        self.handle_method()

    def do_OPTIONS(self):
        self.handle_method()

    def handle_method(self):
        start = time.time()
        parsed = urllib.parse.urlsplit(self.path)

        try:
            segs = normalize_request_path(parsed.path)
        except ValueError:
            self.write_json(400, {"error": "invalid_path", "path": parsed.path})
            self.log_result(400, start)
            return

        if segs == [DEFINITION] and definition_at(self.app.route_dir_abs) is not None:
            if self.command == "POST":
                self.log_result(self.answer_mcp(), start)
                return
            if self.command == "DELETE" or (self.command == "GET" and "text/event-stream" in self.headers.get("Accept", "").lower()):
                self.write_method_not_allowed(["GET", "POST"])
                self.log_result(405, start)
                return

        node, params = self.app.root.match(segs)
        if node is None or (not node.handlers and node.implicit_handler is None):
            status = self.serve_filesystem_fallback(segs, parsed.path)
            self.log_result(status, start)
            return

        handler_path = node.handler_for(self.command)
        if handler_path is not None:
            status = self.handle_handler(handler_path, params or {})
            self.log_result(status, start)
            return

        self.write_method_not_allowed(sorted(node.handlers))
        self.log_result(405, start)

    def write_method_not_allowed(self, allowed: list[str]) -> None:
        body = json.dumps({"error": "method_not_allowed", "allow": allowed}, separators=(",", ":")).encode()
        self.send_response(405)
        self.send_header("Content-Type", "application/json")
        self.send_header("Allow", ", ".join(allowed))
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def handle_handler(self, handler_path: Path, params: dict[str, str]) -> int:
        try:
            st = handler_path.stat()
        except OSError as err:
            self.write_json(500, {"error": "handler_stat_failed", "message": str(err)})
            return 500

        if not is_executable(st):
            return self.serve_static(handler_path)

        return self.execute_handler(handler_path, params)

    def serve_filesystem_fallback(self, segs: list[str], request_path: str) -> int:
        if any("/" in seg for seg in segs):  # never a name; joining an absolute one would leave the route directory
            self.write_json(404, {"error": "not_found", "path": request_path})
            return 404
        fallback = self.app.route_dir_abs.joinpath(*segs) if segs else self.app.route_dir_abs
        if fallback.is_file():
            return self.serve_fallback_file(fallback)
        if fallback.is_dir():
            preferred = self.find_directory_index(fallback)
            if preferred is not None:
                return self.serve_fallback_file(preferred)
            return self.serve_dir_listing(fallback, request_path)
        self.write_json(404, {"error": "not_found", "path": request_path})
        return 404

    def find_directory_index(self, dir_path: Path) -> Optional[Path]:
        for name in ("index.html", "index.htm"):
            path = dir_path / name
            if path.is_file():
                return path
        executable_indexes: list[Path] = []
        try:
            for entry in dir_path.iterdir():
                if not entry.is_file() or not entry.name.startswith("index."):
                    continue
                if is_executable(entry.stat()):
                    executable_indexes.append(entry)
        except OSError:
            return None
        if executable_indexes:
            return sorted(executable_indexes, key=lambda p: p.name)[0]
        return None

    def serve_fallback_file(self, path: Path) -> int:
        try:
            st = path.stat()
        except OSError as err:
            self.write_json(500, {"error": "handler_stat_failed", "message": str(err)})
            return 500
        if is_executable(st):
            return self.execute_handler(path, {})
        return self.serve_static(path)

    def read_body(self) -> bytes:
        length = int(self.headers.get("Content-Length", "0") or "0")
        return self.rfile.read(length) if length > 0 else b""

    def execute_handler(self, path: Path, params: dict[str, str]) -> int:
        request_body = self.read_body()
        env = build_env(self, params)

        try:
            proc = subprocess.Popen(
                [str(path)],
                cwd=str(path.parent),
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )
        except (OSError, ValueError) as err:  # ValueError: a null byte in a value
            self.write_json(502, {"error": "exec_failed", "message": str(err)})
            return 502

        self.app.children.add(proc)
        if self.cancellation is not None:
            self.cancellation.started(proc)
        try:
            stdout, stderr = proc.communicate(request_body, timeout=self.app.command_timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            # Do not wait for the pipes: a grandchild may still hold them.
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                try:
                    stream.close()
                except OSError:
                    pass
            self.write_json(504, {"error": "handler_timeout", "timeout_seconds": self.app.command_timeout})
            return 504
        finally:
            self.app.children.discard(proc)

        if stderr:
            sys.stderr.write(f"  [handler stderr] {stderr.decode('utf-8', errors='replace').rstrip()}\n")
            sys.stderr.flush()

        exit_code = proc.returncode or 0
        body = stdout
        if not body and exit_code != 0 and stderr:
            body = stderr

        status = exit_to_status(exit_code)
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        return status

    def serve_dir_listing(self, dir_path: Path, request_path: str) -> int:
        try:
            entries = sorted(dir_path.iterdir(), key=lambda e: (not e.is_dir(), e.name.lower()))
        except OSError as err:
            self.write_json(500, {"error": "dir_listing_failed", "message": str(err)})
            return 500
        title = f"Index of {request_path or '/'}"
        lines = [f"<!DOCTYPE html><html><head><title>{title}</title></head><body><h1>{title}</h1><ul>"]
        if request_path and request_path != "/":
            lines.append("<li><a href=\"../\">../</a></li>")
        for entry in entries:
            name = entry.name
            if entry.is_dir():
                lines.append(f"<li><a href=\"{name}/\">{name}/</a></li>")
            else:
                lines.append(f"<li><a href=\"{name}\">{name}</a></li>")
        lines.append(f"</ul><footer><p>{SINGLE_USER}</p></footer></body></html>")
        body = "\n".join(lines).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        return 200

    def serve_static(self, handler_path: Path) -> int:
        try:
            data = handler_path.read_bytes()
        except OSError as err:
            self.write_json(500, {"error": "static_read_failed", "message": str(err)})
            return 500

        content_type = mimetypes.guess_type(str(handler_path))[0] or "application/octet-stream"
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)
        return 200

    def write_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def served_at(self) -> tuple[str, str]:
        return split_host_port(self.headers.get("Host") or self.app.listen_addr)

    def answer_mcp(self) -> int:
        """One message over HTTP (MCP §7.1)."""
        id_ = MISSING
        cancellation = Cancellation()
        try:
            body = self.read_body()
            if not origin_allowed(self.headers.get("Origin")):
                raise RpcError(-32600, "Origin is not on this computer", 403)
            message = parse_message(body)
            id_ = message.get("id", MISSING)
            if id_ is MISSING:
                self.send_response(202)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return 202
            version = self.headers.get("MCP-Protocol-Version")
            modern = requested_revision(message) is not None
            earlier = not modern and (message["method"] == "initialize" or version in EARLIER)
            if not earlier:
                if not modern and version is not None and version not in REVISIONS:
                    raise RpcError(-32022, "Unsupported protocol version", 400, {"supported": REVISIONS, "requested": version})
                check_headers(message, self.headers)
                check_meta(message)
            # For earlier clients a lost connection does not mean that the call is cancelled.
            watched = message["method"] == "tools/call" and not earlier
            done = threading.Event()
            if watched:
                threading.Thread(target=self.watch_client, args=(done, cancellation), daemon=True).start()
            try:
                result = result_of(self.app, message, earlier, self, cancellation)
            finally:
                done.set()
            status, data = 200, to_json(reply(id_, result))
        except Exception as caught:
            error = as_rpc_error(caught)
            status, data = error.status, to_json(error_reply(id_, error))
        if cancellation.requested:  # Nobody is there to read the answer.
            self.close_connection = True
            return status
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        return status

    def watch_client(self, done: threading.Event, cancellation: "Cancellation") -> None:
        """Cancels the call if the client closes the connection before it is done."""
        while not done.wait(0.1):
            try:
                readable, _, _ = select.select([self.connection], [], [], 0)
                gone = bool(readable) and not self.connection.recv(1, socket.MSG_PEEK)
            except (OSError, ValueError):
                gone = True
            if gone and not done.is_set():
                cancellation.request()
                return

    def log_message(self, fmt: str, *args):
        sys.stderr.write("%s - - [%s] %s\n" % (self.address_string(), self.log_date_time_string(), fmt % args))

    def log_result(self, status: int, start: float):
        elapsed = time.time() - start
        sys.stderr.write(f"{self.command} {urllib.parse.urlsplit(self.path).path} → {status} ({elapsed:.6f}s)\n")
        sys.stderr.flush()


def normalize_request_path(path: str) -> list[str]:
    segs: list[str] = []
    for segment in path.split("/"):
        if not segment:
            continue
        decoded = urllib.parse.unquote(segment)
        # An encoded separator can hide a ".." inside one segment.
        if "\0" in decoded or ".." in decoded.replace("\\", "/").split("/"):
            raise ValueError("invalid path")
        segs.append(decoded)
    return segs


def build_tree(route_dir: str) -> Node:
    root = Node()
    abs_dir = Path(route_dir).resolve(strict=True)
    for current_root, _, files in os.walk(abs_dir, followlinks=True):
        current_root_path = Path(current_root)
        for filename in files:
            file_path = current_root_path / filename
            method = filename.upper()
            if method in HTTP_METHODS:
                rel = file_path.parent.relative_to(abs_dir)
                segs = [segment for segment in rel.as_posix().split("/") if segment and segment != "."]
                cur = root
                for seg in segs:
                    if seg.startswith(":"):
                        if cur.param is None:
                            cur.param = Node(param_name=seg[1:])
                        cur = cur.param
                    else:
                        cur = cur.literal.setdefault(seg, Node())
                cur.handlers[method] = file_path
            else:
                try:
                    if not is_executable(file_path.stat()):
                        continue
                except OSError:
                    continue
                rel = file_path.relative_to(abs_dir)
                segs = [segment for segment in rel.as_posix().split("/") if segment and segment != "."]
                cur = root
                for seg in segs:
                    if seg.startswith(":"):
                        if cur.param is None:
                            cur.param = Node(param_name=seg[1:])
                        cur = cur.param
                    else:
                        cur = cur.literal.setdefault(seg, Node())
                cur.implicit_handler = file_path
    return root


def collect_routes(node: Node, prefix: str, items: list[tuple[str, str, Path, str]]) -> None:
    route = "/" if not prefix else f"/{prefix}"
    for method, path in node.handlers.items():
        try:
            tag = "exec" if is_executable(path.stat()) else "static"
        except OSError:
            tag = "unknown"
        items.append((route, method, path, tag))
    if node.implicit_handler is not None:
        items.append((route, "*", node.implicit_handler, "exec"))
    for seg in sorted(node.literal):
        collect_routes(node.literal[seg], join_prefix(prefix, seg), items)
    if node.param is not None:
        collect_routes(node.param, join_prefix(prefix, f":{node.param.param_name}"), items)


def join_prefix(prefix: str, seg: str) -> str:
    return seg if not prefix else f"{prefix}/{seg}"


def print_routes(root: Node, route_dir: str) -> None:
    sys.stderr.write(f"routes from {route_dir}:\n")
    items: list[tuple[str, str, Path, str]] = []
    collect_routes(root, "", items)
    items.sort(key=lambda item: (item[0], item[1]))
    for route, method, path, tag in items:
        sys.stderr.write(f"  {method:<7} {route:<45} → {path} [{tag}]\n")
    sys.stderr.flush()


def build_env(handler: Handler, params: dict[str, str]) -> dict[str, str]:
    parsed = urllib.parse.urlsplit(handler.path)
    env = dict(os.environ)
    env["REQUEST_METHOD"] = handler.command
    env["REQUEST_URI"] = handler.path
    env["REQUEST_PATH"] = parsed.path
    env["QUERY_STRING"] = parsed.query
    env["CONTENT_TYPE"] = handler.headers.get("Content-Type", "")
    env["CONTENT_LENGTH"] = handler.headers.get("Content-Length", "")
    # Over stdio (MCP §4.2) there is no connection to describe.
    connected = handler.client_address is not None
    env["REMOTE_ADDR"] = f"{handler.client_address[0]}:{handler.client_address[1]}" if connected else ""

    server_name, server_port = handler.served_at()
    env["SERVER_NAME"] = server_name
    if server_port or not connected:
        env["SERVER_PORT"] = server_port

    for key, value in params.items():
        env[f"PARAM_{env_key(key)}"] = value

    seen_query: set[str] = set()
    for key, value in urllib.parse.parse_qsl(parsed.query, keep_blank_values=True):
        if key not in seen_query:
            seen_query.add(key)
            env[f"QUERY_{env_key(key)}"] = value

    seen_headers = {"content-type", "content-length"}
    for key in handler.headers:
        lower = key.lower()
        if lower in seen_headers:
            continue
        seen_headers.add(lower)
        env[f"HTTP_{key.upper().replace('-', '_')}"] = handler.headers.get(key, "")

    return env


def split_host_port(value: str) -> tuple[str, str]:
    if not value:
        return "", ""
    if value.startswith("[") and "]" in value:
        end = value.find("]")
        host = value[1:end]
        rest = value[end + 1 :]
        if rest.startswith(":"):
            return host, rest[1:]
        return host, ""
    if value.count(":") == 1:
        host, port = value.rsplit(":", 1)
        return host, port
    return value, ""


def env_key(value: str) -> str:
    return value.upper().replace("-", "_")


def exit_to_status(code: int) -> int:
    if code == 0:
        return 200
    if code == 1:
        return 400
    return 500


def is_executable(st: os.stat_result) -> bool:
    return bool(st.st_mode & (stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH))


def log(line: str) -> None:
    sys.stderr.write(f"{line}\n")
    sys.stderr.flush()


# JSON


def refuse_number(text: str):
    raise ValueError(f"{text} is not a JSON number")


def finite(text: str) -> float:
    number = float(text)
    return number if math.isfinite(number) else refuse_number(text)


def from_json(data: bytes) -> Any:
    try:
        return json.loads(data.decode("utf-8-sig"), parse_float=finite, parse_constant=refuse_number)
    except RecursionError:
        raise ValueError("it is nested too deeply") from None


def to_json(value: Any) -> bytes:
    try:
        return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()
    except UnicodeEncodeError:  # half of a surrogate pair, which only an escape can hold
        return json.dumps(value, separators=(",", ":")).encode()


# MCP definition files (MCP §2, §3, §5)

DEFINITION = "mcp.json"
TOOL_NAME = re.compile(r"[A-Za-z0-9_-]{1,64}")
HEADER_NAME = re.compile(r"[A-Za-z0-9_!#$%&'*+.^`|~-]+")
HEADER_VALUE = re.compile(r"[^\0\r\n]*")
CONTENT_HEADERS = {"content-type", "content-length"}
BODY_METHODS = ["POST", "PUT", "PATCH"]
CALL_METHODS = ["GET", *BODY_METHODS, "DELETE"]


def is_text(value: Any) -> bool:
    return isinstance(value, str)


def is_object(value: Any) -> bool:
    return isinstance(value, dict)


def is_schema(value: Any) -> bool:
    return isinstance(value, (dict, bool))


def is_object_schema(value: Any) -> bool:
    if not is_object(value) or value.get("type") != "object":
        return False
    properties, required = value.get("properties", {}), value.get("required", [])
    return is_object(properties) and all(map(is_schema, properties.values())) and isinstance(required, list) and all(map(is_text, required))


# Each field: what it must be, and the check for it.
ROOT_FIELDS = {
    "default": ('"include" or "exclude"', lambda value: value in ("include", "exclude")),
    "name": ("text", is_text),
    "instructions": ("text", is_text),
}
FILE_FIELDS = {"tools": ("an object", is_object)}
ENTRY_FIELDS = {
    "name": ("1 to 64 of A-Z a-z 0-9 _ -", lambda value: is_text(value) and TOOL_NAME.fullmatch(value)),
    "title": ("text", is_text),
    "description": ("text", is_text),
    "path": ('a JSON Schema with "type": "object"', is_object_schema),
    "query": ('a JSON Schema with "type": "object", or false', lambda value: value is False or is_object_schema(value)),
    "headers": ('a JSON Schema with "type": "object"', is_object_schema),
    "body": ("a JSON Schema, true or false", is_schema),
    "contentType": ("a content type", lambda value: is_text(value) and HEADER_VALUE.fullmatch(value) and is_unicode(value)),
    "method": ("an HTTP method", lambda value: is_text(value) and value in HTTP_METHODS),
    "annotations": ("an object", is_object),
}


@dataclass
class Tool:
    route: str
    path: Path
    method: Optional[str]  # None when the call decides
    content_type: Optional[str]
    label: str
    definition: dict[str, Any]


@dataclass
class Loaded:
    """The tools as the definition files describe them now. `root` is None when MCP is off."""

    root: Optional[dict[str, Any]] = None
    root_problem: Optional[str] = None
    tools: list[Tool] = field(default_factory=list)
    invalid: list[str] = field(default_factory=list)
    left_out: list[str] = field(default_factory=list)


def is_unicode(value: str) -> bool:
    """Whether it has no half of a surrogate pair, which a JSON escape can write and UTF-8 cannot."""
    try:
        value.encode()
        return True
    except UnicodeEncodeError:
        return False


def check_fields(value: dict[str, Any], fields: dict, where: str = "") -> None:
    for name, content in value.items():
        if name not in fields:
            raise ValueError(f'{where}unknown field "{name}"')
        expected, fits = fields[name]
        if not fits(content):
            raise ValueError(f'{where}"{name}" must be {expected}')


def params_of(route: str) -> list[str]:
    return [segment[1:] for segment in route.split("/") if segment.startswith(":")]


def definition_at(directory: Path) -> Optional[Path]:
    """The definition file directly in `directory`. An executable one is a handler (MCP §2.1)."""
    path = directory / DEFINITION
    try:
        st = path.stat()
    except OSError:
        return None
    return path if stat.S_ISREG(st.st_mode) and not is_executable(st) else None


def read_definition(app: App, path: Path, routes: dict[Path, str]) -> dict[str, Any]:
    """What the file says, or an error that says why it is invalid (MCP §5.1)."""
    directory = path.parent
    at_root = directory == app.route_dir_abs
    content = from_json(path.read_bytes())
    if not is_object(content):
        raise ValueError("it must hold one JSON object")
    check_fields(content, {**ROOT_FIELDS, **FILE_FIELDS} if at_root else FILE_FIELDS)
    if at_root and "default" not in content:
        raise ValueError(f'"default" must be {ROOT_FIELDS["default"][0]}')
    names = os.listdir(directory)
    for key, entry in content.get("tools", {}).items():
        where = f'tools: "{key}": '
        handler = directory / key
        if key not in names:
            raise ValueError(f"{where}there is no such file here")
        st = handler.stat()
        is_method_file = key.upper() in HTTP_METHODS
        if not stat.S_ISREG(st.st_mode) or not (is_method_file or is_executable(st)):
            raise ValueError(f"{where}this is not a handler")
        if isinstance(entry, bool):
            continue
        if not is_object(entry):
            raise ValueError(f"{where}must be true, false or an object")
        check_fields(entry, ENTRY_FIELDS, where)
        if "method" in entry and is_method_file:
            raise ValueError(f'{where}"method" is only for a handler of all methods')
        # A handler added since startup has no route yet.
        route = routes.get(handler) or "/" + handler.relative_to(app.route_dir_abs).as_posix()
        for name in entry.get("path", {}).get("properties", {}):
            if name not in params_of(route):
                raise ValueError(f'{where}"path" has "{name}", which is no parameter of {route}')
        for name in entry.get("headers", {}).get("properties", {}):
            if name.lower() in CONTENT_HEADERS:
                raise ValueError(f'{where}"headers" cannot have {name}')
    return content


def tool_name(method: str, route: str) -> str:
    """MCP §3."""
    segments = [f"by_{segment[1:]}" if segment.startswith(":") else segment for segment in route.split("/") if segment]
    return re.sub(r"[^A-Za-z0-9_-]", "_", "_".join([*([] if method == "*" else [method.lower()]), *segments]))


def tool_of(method: str, route: str, path: Path, entry: dict[str, Any]) -> Tool:
    """The tool for a route; `entry` has what its definition file says about it (MCP §3, §4.1)."""
    fixed = entry.get("method") if method == "*" else method
    params = params_of(route)
    query = entry.get("query", {"type": "object"})
    body = entry.get("body", fixed is None or fixed in BODY_METHODS)
    properties: dict[str, Any] = {}
    required: list[str] = []

    def offer(name: str, schema: Any, needed: bool) -> None:
        properties[name] = schema
        if needed:
            required.append(name)

    if params:
        written = entry.get("path", {})
        offer(
            "path",
            {
                "type": "object",
                **written,
                "properties": {**{name: {"type": "string"} for name in params}, **written.get("properties", {})},
                "required": list(dict.fromkeys(params)),
                "additionalProperties": False,
            },
            True,
        )
    if query is not False:
        offer("query", query, bool(query.get("required")))
    if "headers" in entry:
        offer("headers", entry["headers"], bool(entry["headers"].get("required")))
    if body is True:
        offer("body", {"description": "The request body. Text is sent as it is, and any other value as JSON."}, False)
    elif body is not False:
        offer("body", body, True)
    if fixed is None:
        offer("method", {"type": "string", "enum": CALL_METHODS, "description": "Default: POST with a body, and GET without."}, False)

    definition = {"name": entry.get("name") or tool_name(method, route)}
    if "title" in entry:
        definition["title"] = entry["title"]
    definition["description"] = entry.get("description", route if method == "*" else f"{method} {route}")
    definition["inputSchema"] = {
        "type": "object",
        "properties": properties,
        **({"required": required} if required else {}),
        "additionalProperties": False,
    }
    if "annotations" in entry:
        definition["annotations"] = entry["annotations"]
    return Tool(route, path, fixed, entry.get("contentType"), f"{method} {route}", definition)


def load_tools(app: App) -> Loaded:
    loaded = Loaded()
    items: list[tuple[str, str, Path, str]] = []
    collect_routes(app.root, "", items)
    items.sort(key=lambda item: (item[0], item[1]))
    routes = {path: route for route, _, path, _ in items}
    files: dict[Path, tuple[Optional[dict[str, Any]], Optional[str]]] = {}

    def load(directory: Path) -> tuple[Optional[dict[str, Any]], Optional[str]]:
        if directory not in files:
            content = problem = None
            path = definition_at(directory)
            if path is not None:
                try:
                    content = read_definition(app, path, routes)
                except (OSError, ValueError) as err:
                    problem = f"{path}: {err}"
                    loaded.invalid.append(problem)
            files[directory] = content, problem
        return files[directory]

    loaded.root, loaded.root_problem = load(app.route_dir_abs)
    if loaded.root is None and loaded.root_problem is None:
        return loaded
    named: dict[str, list[Tool]] = {}
    for route, method, path, _ in items:
        content, problem = load(path.parent)
        if problem or loaded.root_problem:
            continue
        by_default = loaded.root["default"] == "include" and method not in ("HEAD", "OPTIONS")
        entry = (content or {}).get("tools", {}).get(path.name, by_default)
        if entry is not False:
            tool = tool_of(method, route, path, {} if entry is True else entry)
            loaded.tools.append(tool)
            named.setdefault(tool.definition["name"], []).append(tool)
    for name, same in named.items():
        why = "is too long" if not TOOL_NAME.fullmatch(name) else "is not unique" if len(same) > 1 else None
        if why:
            loaded.left_out.append(f"tool name {name} {why}, so MCP leaves out: {', '.join(tool.label for tool in same)}")
            loaded.tools = [tool for tool in loaded.tools if tool.definition["name"] != name]
    return loaded


def current_tools(app: App) -> Loaded:
    """`load_tools`, with each problem logged when it appears."""
    with app.mcp_lock:
        loaded = load_tools(app)
        problems = [*loaded.invalid, *loaded.left_out]
        for problem in problems:
            if problem not in app.mcp_problems:
                log(f"mcp: {problem}")
        app.mcp_problems = set(problems)
    return loaded


# MCP calls (MCP §4)


class Cancellation:
    """Kills the handler of a call that its client has given up."""

    def __init__(self):
        self.lock = threading.Lock()
        self.requested = False
        self.proc: Optional[subprocess.Popen] = None

    def started(self, proc: subprocess.Popen) -> None:
        with self.lock:
            self.proc = proc
            if self.requested:
                proc.kill()

    def request(self) -> None:
        with self.lock:
            self.requested = True
            if self.proc is not None:
                self.proc.kill()


class ArgumentError(Exception):
    pass


class Call(Handler):
    """The request that a tool call stands for (MCP §4.2). `Handler` answers it, and the answer is kept."""

    def __init__(self, app: App, method: str, target: str, headers: Message, body: bytes, carrier: Optional[Handler], cancellation: Cancellation):
        # Not that of BaseHTTPRequestHandler, which reads the request from a socket.
        self.app = app
        self.command = method
        self.path = target
        self.headers = headers
        self.rfile = io.BytesIO(body)
        self.wfile = io.BytesIO()
        self.carrier = carrier
        self.client_address = carrier.client_address if carrier else None
        self.cancellation = cancellation
        self.answered: dict[str, str] = {}

    def served_at(self) -> tuple[str, str]:
        return self.carrier.served_at() if self.carrier else ("", "")

    def send_response(self, code, message=None):
        self.answered = {}

    def send_header(self, keyword, value):
        self.answered[keyword] = value

    def end_headers(self):
        pass

    def run(self, tool: Tool) -> int:
        start = time.time()
        path = urllib.parse.urlsplit(self.path).path
        node, params = self.app.root.match(normalize_request_path(path))
        # A literal segment can win over the tool's parameter; then this is another handler's URL.
        if node is None or node.handler_for(self.command) != tool.path:
            self.write_json(404, {"error": "not_found", "path": path})
            status = 404
        else:
            status = self.handle_handler(tool.path, params or {})
        log(f"mcp: {self.command} {self.path} → {status} ({time.time() - start:.6f}s)")
        return status


def is_scalar(value: Any) -> bool:
    return isinstance(value, (str, int, float))


def scalar_text(value: Any) -> str:
    return value if is_text(value) else json.dumps(value)


def request_of(tool: Tool, given: dict[str, Any]) -> tuple[str, str, Message, bytes]:
    """The parts of the equivalent request: method, target, headers and body (MCP §4.2, §4.3)."""
    offered = tool.definition["inputSchema"]
    for name in given:
        if name not in offered["properties"]:
            raise ArgumentError(f"unknown argument {name}; expected {', '.join(offered['properties']) or 'none'}")

    def group(name: str) -> dict[str, Any]:
        value = given.get(name, {})
        if not is_object(value):
            raise ArgumentError(f"{name} must be an object")
        return value

    def encode(value: Any, where: str) -> str:
        try:
            return urllib.parse.quote(scalar_text(value), safe="")
        except UnicodeEncodeError:
            raise ArgumentError(f"{where} is not valid Unicode") from None

    values = group("path")
    params = params_of(tool.route)
    for name in values:
        if name not in params:
            raise ArgumentError(f"unknown parameter path.{name}")
    segments = []
    for segment in filter(None, tool.route.split("/")):
        if not segment.startswith(":"):
            segments.append(urllib.parse.quote(segment, safe="", errors="replace"))
            continue
        name = segment[1:]
        if name not in values:
            raise ArgumentError(f"path.{name} is required")
        if not is_scalar(values[name]):
            raise ArgumentError(f"path.{name} must be text, a number or a boolean")
        value = encode(values[name], f"path.{name}")
        try:
            usable = value != "." and len(normalize_request_path(value)) == 1
        except ValueError:
            usable = False
        if not usable:
            raise ArgumentError(f"path.{name} is not a usable path segment")
        segments.append(value)
    for name in offered.get("required", []):
        if name not in given:
            raise ArgumentError(f"{name} is required")

    query = []
    for name, value in group("query").items():
        items = value if isinstance(value, list) else [value]
        if not all(map(is_scalar, items)):
            raise ArgumentError(f"query.{name} must be text, a number, a boolean or an array of these")
        query += [f"{encode(name, 'query')}={encode(item, f'query.{name}')}" for item in items]

    headers = Message()
    for name, value in group("headers").items():
        if not HEADER_NAME.fullmatch(name) or name.lower() in CONTENT_HEADERS:
            raise ArgumentError(f"headers.{name} is not allowed")
        if not is_scalar(value) or not HEADER_VALUE.fullmatch(scalar_text(value)) or not is_unicode(scalar_text(value)):
            raise ArgumentError(f"headers.{name} must be one line of text, a number or a boolean")
        headers[name] = scalar_text(value)

    method = given.get("method", "POST" if "body" in given else "GET")
    if method not in CALL_METHODS:
        raise ArgumentError(f"method must be one of {', '.join(CALL_METHODS)}")
    body = b""
    if "body" in given:
        text = is_text(given["body"])
        if text and not is_unicode(given["body"]):
            raise ArgumentError("body is not valid Unicode")
        body = given["body"].encode() if text else to_json(given["body"])
        headers["Content-Type"] = tool.content_type or ("text/plain; charset=utf-8" if text else "application/json")
        headers["Content-Length"] = str(len(body))
    target = "/" + "/".join(segments) + (f"?{'&'.join(query)}" if query else "")
    return tool.method or method, target, headers, body


def text_content(value: str) -> dict[str, Any]:
    return {"type": "text", "text": value}


def content_of(data: bytes, content_type: str, path: str) -> dict[str, Any]:
    """MCP §4.4."""
    try:
        return text_content(data.decode())
    except UnicodeDecodeError:
        pass
    mime_type = content_type.split(";")[0].strip()
    encoded = base64.b64encode(data).decode()
    kind = mime_type.split("/")[0]
    if kind in ("image", "audio"):
        return {"type": kind, "data": encoded, "mimeType": mime_type}
    # Handler output is labelled JSON whatever it is, and JSON would have been text.
    if mime_type == "application/json":
        mime_type = "application/octet-stream"
    return {"type": "resource", "resource": {"uri": f"fsrouter:{path}", "mimeType": mime_type, "blob": encoded}}


def call_tool(app: App, tool: Tool, given: dict[str, Any], carrier: Optional[Handler], cancellation: Cancellation) -> dict[str, Any]:
    try:
        method, target, headers, body = request_of(tool, given)
    except ArgumentError as err:
        report = to_json({"error": "invalid_arguments", "message": str(err)}).decode()
        return {"content": [text_content(report)], "isError": True}
    call = Call(app, method, target, headers, body, carrier, cancellation)
    status = call.run(tool)
    content = content_of(call.wfile.getvalue(), call.answered["Content-Type"], target.split("?")[0])
    return {"content": [content], "isError": status >= 400, "_meta": {"fsrouter/status": status}}


# MCP messages (MCP §6)

MCP_VERSION = "1.0.0"
REVISION = "2026-07-28"
EARLIER = ["2025-11-25", "2025-06-18"]
REVISIONS = [REVISION, *EARLIER]
META = "io.modelcontextprotocol/"
MISSING = object()


class RpcError(Exception):
    """An error to answer with: `code` is JSON-RPC's, `status` HTTP's."""

    def __init__(self, code: int, message: str, status: int = 200, data: Any = None):
        super().__init__(message)
        self.code = code
        self.status = status
        self.data = data


def reply(id_: Any, result: dict[str, Any]) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": id_, "result": result}


def error_reply(id_: Any, error: RpcError) -> dict[str, Any]:
    content = {"code": error.code, "message": str(error)}
    if error.data is not None:
        content["data"] = error.data
    return {"jsonrpc": "2.0", **({} if id_ is MISSING else {"id": id_}), "error": content}


def parse_message(data: bytes) -> dict[str, Any]:
    try:
        message = from_json(data)
    except ValueError:
        raise RpcError(-32700, "Parse error", 400) from None
    if is_object(message) and message.get("jsonrpc") == "2.0" and is_text(message.get("method")) and is_object(message.get("params", {})):
        id_ = message.get("id", "")
        if is_text(id_) or (isinstance(id_, (int, float)) and not isinstance(id_, bool) and id_ == int(id_)):
            return message
    raise RpcError(-32600, "Invalid request: expected one JSON-RPC request or notification", 400)


def meta_of(message: dict[str, Any]) -> dict[str, Any]:
    meta = message.get("params", {}).get("_meta")
    return meta if is_object(meta) else {}


def requested_revision(message: dict[str, Any]) -> Any:
    return meta_of(message).get(f"{META}protocolVersion")


def check_meta(message: dict[str, Any]) -> None:
    """The metadata that revision 2026-07-28 wants in each request."""
    version = requested_revision(message)
    if version is None:
        raise RpcError(-32602, f"Missing _meta {META}protocolVersion. Supported: {', '.join(REVISIONS)}", 400)
    if version not in REVISIONS:
        raise RpcError(-32022, "Unsupported protocol version", 400, {"supported": REVISIONS, "requested": version})
    if not is_object(meta_of(message).get(f"{META}clientCapabilities")):
        raise RpcError(-32602, f"Missing _meta {META}clientCapabilities", 400)


def unwrap(value: str) -> str:
    match = re.fullmatch(r"=\?base64\?(.*)\?=", value)
    try:
        return base64.b64decode(match[1]).decode() if match else value
    except (binascii.Error, UnicodeDecodeError):
        return value


def check_headers(message: dict[str, Any], headers: Message) -> None:
    """The headers that revision 2026-07-28 wants to match the message."""
    expected = {"MCP-Protocol-Version": requested_revision(message), "Mcp-Method": message["method"]}
    if message["method"] == "tools/call":
        expected["Mcp-Name"] = message.get("params", {}).get("name")
    for name, value in expected.items():
        header = headers.get(name)
        if header is None:
            raise RpcError(-32020, f"Header mismatch: {name} is missing", 400)
        if value is not None and unwrap(header) != value:
            raise RpcError(-32020, f"Header mismatch: {name} '{header}' does not match the body", 400)


def result_of(app: App, message: dict[str, Any], earlier: bool, carrier: Optional[Handler], cancellation: Cancellation) -> dict[str, Any]:
    """The result for one request. `earlier` is for a client that opened with `initialize`, `carrier` the HTTP request."""
    method, params = message["method"], message.get("params", {})
    loaded = current_tools(app)
    root = loaded.root or {}
    server_info = {"name": root.get("name", "fsrouter"), "version": MCP_VERSION}
    instructions = "\n\n".join(filter(None, [SINGLE_USER, root.get("instructions")]))
    capabilities = {"tools": {}}
    uncached = {"ttlMs": 0, "cacheScope": "private"}

    def complete(result: dict[str, Any]) -> dict[str, Any]:
        return {"resultType": "complete", **result, "_meta": {**result.get("_meta", {}), f"{META}serverInfo": server_info}}

    if method == "server/discover":
        return complete({"supportedVersions": REVISIONS, "capabilities": capabilities, "instructions": instructions, **uncached})
    if earlier and method == "initialize":
        version = params.get("protocolVersion")
        return {
            "protocolVersion": version if version in EARLIER else EARLIER[0],
            "capabilities": capabilities,
            "serverInfo": server_info,
            "instructions": instructions,
        }
    if earlier and method == "ping":
        return {}
    if method not in ("tools/list", "tools/call"):
        raise RpcError(-32601, f"Method not found: {method}", 200 if earlier else 404)
    if loaded.root is None:
        raise RpcError(-32603, loaded.root_problem or f"there is no {app.route_dir_abs / DEFINITION}")
    if method == "tools/list":
        return complete({"tools": [tool.definition for tool in loaded.tools], **uncached})
    name, given = params.get("name"), params.get("arguments", {})
    if not is_text(name):
        raise RpcError(-32602, "Invalid params: name must be text")
    if not is_object(given):
        raise RpcError(-32602, "Invalid params: arguments must be an object")
    for tool in loaded.tools:
        if tool.definition["name"] == name:
            return complete(call_tool(app, tool, given, carrier, cancellation))
    raise RpcError(-32602, f"Unknown tool: {name}")


def as_rpc_error(error: Exception) -> RpcError:
    """The error to send: any other one is a mistake in here, or a file that went away."""
    if isinstance(error, RpcError):
        return error
    log(f"error: mcp: {error!r}")
    return RpcError(-32603, "Internal error")


def origin_allowed(origin: Optional[str]) -> bool:
    """Whether a page at this `Origin` is on this computer."""
    if origin is None:
        return True
    try:
        host = urllib.parse.urlsplit(origin).hostname or ""
    except ValueError:
        return False
    return host in ("localhost", "::1") or re.fullmatch(r"127\.[0-9]+\.[0-9]+\.[0-9]+", host) is not None


def serve_stdio(app: App) -> int:
    """Speak MCP on stdin and stdout (MCP §7.2) until the input ends or a signal comes, then shut down (§9)."""
    write_lock = threading.Lock()
    running: dict[Any, Cancellation] = {}
    calls: set[threading.Thread] = set()
    opened = stopping = False

    def write(message: dict[str, Any]) -> None:
        data = memoryview(to_json(message) + b"\n")
        with write_lock:
            try:
                while data:
                    data = data[os.write(1, data) :]
            except OSError:
                pass  # The client may leave before it has read everything.

    def answer(message: dict[str, Any], earlier: bool, cancellation: Cancellation) -> None:
        id_ = message["id"]
        try:
            answered = reply(id_, result_of(app, message, earlier, None, cancellation))
        except Exception as caught:
            answered = error_reply(id_, as_rpc_error(caught))
        if running.get(id_) is cancellation:
            running.pop(id_, None)
        if not cancellation.requested:
            write(answered)
        calls.discard(threading.current_thread())

    def handle(line: bytes) -> None:
        nonlocal opened
        id_ = MISSING
        try:
            message = parse_message(line)
            id_ = message.get("id", MISSING)
            method, params = message["method"], message.get("params", {})
            if id_ is MISSING:
                cancelled = params.get("requestId")
                cancellation = running.get(cancelled) if is_scalar(cancelled) else None
                if method == "notifications/cancelled" and cancellation is not None:
                    cancellation.request()
                return
            opened = opened or method == "initialize"
            earlier = opened and requested_revision(message) is None
            if not earlier:
                check_meta(message)
        except RpcError as error:
            write(error_reply(id_, error))
            return
        cancellation = running[id_] = Cancellation()
        call = threading.Thread(target=answer, args=(message, earlier, cancellation), daemon=True)
        calls.add(call)
        call.start()

    def stop(signum, frame):
        nonlocal stopping
        if not stopping:
            stopping = True
            raise KeyboardInterrupt

    log(f"speaking MCP on stdin and stdout (timeout {app.command_timeout}s)\n{SINGLE_USER}")
    try:
        for sig in (signal.SIGINT, signal.SIGTERM):
            signal.signal(sig, stop)
        for line in sys.stdin.buffer:
            if line.strip():
                handle(line)
    except KeyboardInterrupt:
        pass
    stopping = True
    log("shutting down...")

    def wait_for_calls(seconds: float) -> None:
        deadline = time.monotonic() + seconds
        for call in list(calls):
            call.join(max(0, deadline - time.monotonic()))

    wait_for_calls(SHUTDOWN_SECONDS)
    for proc in list(app.children):
        proc.kill()
    wait_for_calls(1)
    # Not in the middle of a message, unless the client has stopped reading.
    write_lock.acquire(timeout=1)
    return 0


def env_or(key: str, fallback: str) -> str:
    value = os.environ.get(key)
    return value if value else fallback


def parse_listen_addr(addr: str) -> tuple[str, int]:
    if addr.startswith(":"):
        return "", int(addr[1:])
    if addr.startswith("[") and "]" in addr:
        host, port = split_host_port(addr)
        return host, int(port)
    if addr.count(":") == 1:
        host, port = addr.rsplit(":", 1)
        return host, int(port)
    return addr, 8080


def main() -> int:
    sys.stderr.reconfigure(encoding="utf-8", errors="backslashreplace")
    route_dir = env_or("ROUTE_DIR", "./routes")
    listen_addr = env_or("LISTEN_ADDR", "127.0.0.1:8080")
    try:
        timeout_seconds = int(env_or("COMMAND_TIMEOUT", "30"))
    except ValueError:
        timeout_seconds = 30
    if timeout_seconds <= 0:
        timeout_seconds = 30
    mcp_stdio = os.environ.get("MCP_STDIO", "")
    if mcp_stdio not in ("", "0", "1"):
        log(f"invalid MCP_STDIO: {mcp_stdio}")
        return 1

    try:
        root = build_tree(route_dir)
    except OSError as err:
        sys.stderr.write(f"failed to scan {route_dir}: {err}\n")
        sys.stderr.flush()
        return 1

    print_routes(root, route_dir)
    app = App(root, timeout_seconds, listen_addr, Path(route_dir).resolve())
    loaded = current_tools(app)
    if loaded.invalid:
        log(f"not started: {len(loaded.invalid)} invalid MCP definition file(s), listed above")
        return 1
    for tool in loaded.tools:
        log(f"MCP  {tool.definition['name']}  →  {tool.label}")
    if mcp_stdio == "1":
        if loaded.root is None:
            log(f"MCP_STDIO needs {app.route_dir_abs / DEFINITION}")
            return 1
        return serve_stdio(app)

    host, port = parse_listen_addr(listen_addr)
    server = FsrouterServer((host, port), Handler, app)

    def shutdown_handler(signum, frame):
        sys.stderr.write("shutting down...\n")
        sys.stderr.flush()
        threading.Thread(target=server.shutdown, daemon=True).start()

    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, shutdown_handler)

    bound_host, bound_port = server.server_address[:2]
    display_addr = listen_addr if listen_addr else f"{bound_host}:{bound_port}"
    sys.stderr.write(f"listening on {display_addr} (timeout {timeout_seconds}s)\n{SINGLE_USER}\n")
    if not listen_addr.startswith(("127.", "localhost:", "[::1]:")):
        sys.stderr.write(f"LISTEN_ADDR={listen_addr} also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.\n")
    sys.stderr.flush()

    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
