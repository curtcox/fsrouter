"""The checks of spec/MCP.md §9, for an implementation that supports MCP: run.py --mcp.

FSROUTER_IMPL chooses the implementation, as for the base suite. Numbers in the test names are those
of the table in §9.
"""

import base64
import json
import os
import select
import signal
import subprocess
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import test_compliance as base

SENTENCE = "fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in."
REVISION = "2026-07-28"
EARLIER = ["2025-11-25", "2025-06-18"]
META = "io.modelcontextprotocol/"
CLIENT = {META + "protocolVersion": REVISION, META + "clientCapabilities": {}}
INCLUDE = {"default": "include"}

# Prints what the handler was given.
REPORT = """#!/usr/bin/env python3
import json, os, re, sys
given = {k: v for k, v in os.environ.items() if re.match("(REQUEST_|QUERY_|PARAM_|CONTENT_|HTTP_X|SERVER_|REMOTE_)", k)}
print(json.dumps({**given, "input": sys.stdin.buffer.read().decode(), "cwd": os.getcwd()}))
"""


def sh(code: str) -> str:
    return f"#!/bin/sh\n{code}\n"


def put(routes: Path, name: str, content) -> None:
    """Text that starts with #! becomes executable, and anything but text and bytes is written as JSON."""
    path = routes / name
    path.parent.mkdir(parents=True, exist_ok=True)
    if not isinstance(content, (str, bytes)):
        content = json.dumps(content, indent=2)
    data = content.encode() if isinstance(content, str) else content
    path.write_bytes(data)
    path.chmod(0o755 if data.startswith(b"#!") else 0o644)


def message(id_, method: str, params: dict | None = None) -> dict:
    return {"jsonrpc": "2.0", "id": id_, "method": method, "params": {**(params or {}), "_meta": CLIENT}}


class Server(base.RunningServer):
    """A server over HTTP, with what a test needs to speak MCP to it."""

    def logs(self) -> str:
        # Not through the file object: the server writes at the same offset.
        size = os.fstat(self.log_file.fileno()).st_size
        return os.pread(self.log_file.fileno(), size, 0).decode("utf-8", "replace")

    def post(self, content, headers: dict | None = None):
        given = {"MCP-Protocol-Version": REVISION, "Accept": "application/json, text/event-stream", "Content-Type": "application/json"}
        if isinstance(content, dict):
            given["Mcp-Method"] = content.get("method", "")
            name = (content.get("params") or {}).get("name")
            if isinstance(name, str):
                given["Mcp-Name"] = name
        given.update(headers or {})
        given = {name: value for name, value in given.items() if value is not None}
        body = content if isinstance(content, (str, bytes)) else json.dumps(content)
        status, answered, data = self.request("POST", "/mcp.json", body=body, headers=given)
        if data:
            assert answered.get_content_type() == "application/json", answered.get_content_type()
        return status, json.loads(data) if data else None

    def ask(self, method: str, params: dict | None = None) -> dict:
        status, answer = self.post(message(1, method, params))
        assert status == 200 and answer["id"] == 1 and answer["jsonrpc"] == "2.0", (status, answer)
        return answer

    def tools(self) -> list[dict]:
        return self.ask("tools/list")["result"]["tools"]

    def names(self) -> list[str]:
        return [tool["name"] for tool in self.tools()]

    def call(self, name: str, arguments: dict | None = None) -> dict:
        params = {"name": name} if arguments is None else {"name": name, "arguments": arguments}
        answer = self.ask("tools/call", params)
        return answer.get("result") or answer

    def outcome(self, name: str, arguments: dict | None = None):
        """isError, the HTTP status and the text of a call."""
        result = self.call(name, arguments)
        assert len(result["content"]) == 1, result
        return result["isError"], result["_meta"].get("fsrouter/status"), result["content"][0].get("text")


class McpTests(unittest.TestCase):
    maxDiff = None
    # Builds the implementation, exactly as the base suite does.
    setUpClass = classmethod(base.FsrouterComplianceTests.setUpClass.__func__)
    tearDownClass = classmethod(base.FsrouterComplianceTests.tearDownClass.__func__)

    def tree(self, files: dict) -> Path:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        routes = Path(directory.name).resolve()
        for name, content in files.items():
            put(routes, name, content)
        return routes

    def start(self, files: dict, timeout_seconds: int = 5) -> Server:
        server = Server(self.command, self.command_cwd, self.tree(files), timeout_seconds)
        self.addCleanup(server.stop)
        return server.__enter__()

    def run_until_exit(self, routes: Path, **env: str) -> tuple[int, str]:
        given = {**os.environ, "ROUTE_DIR": str(routes), "LISTEN_ADDR": f"127.0.0.1:{Server._free_port()}", **env}
        process = subprocess.run(
            self.command, cwd=str(self.command_cwd), env=given, stdin=subprocess.DEVNULL, capture_output=True, timeout=30
        )
        self.assertNotIn(b"MCP  ", process.stdout)
        return process.returncode, (process.stdout + process.stderr).decode("utf-8", "replace")

    # Definition files

    def test_01_without_a_root_file_nothing_is_different(self):
        server = self.start({"users/GET": "x", "users/mcp.json": "not JSON"})
        self.assertEqual(server.request("GET", "/mcp.json")[0], 404)
        self.assertEqual(server.request("POST", "/mcp.json", body="{}")[0], 404)
        self.assertEqual(server.request("GET", "/users/mcp.json")[2], b"not JSON")
        self.assertNotIn("MCP  ", server.logs())

    def test_01_an_executable_mcp_json_is_a_handler(self):
        server = self.start({"mcp.json": sh("echo mine"), "a/GET": "x"})
        self.assertEqual(server.request("POST", "/mcp.json", body="{}")[2], b"mine\n")

    def test_02_05_include_offers_every_handler_described_from_its_route(self):
        server = self.start(
            {
                "mcp.json": INCLUDE,
                "GET": "home",
                "health": sh("echo ok"),
                "notes.txt": "not a handler",
                "reports/daily.py": sh("echo ok"),
                "users/:id/GET": REPORT,
                "users/:id/DELETE": REPORT,
                "users/:id/HEAD": REPORT,
                "users/OPTIONS": REPORT,
                "other/mcp.json": {"servers": "of another program"},
            }
        )
        tools = server.tools()
        self.assertEqual(
            [(tool["name"], tool["description"]) for tool in tools],
            [
                ("get", "GET /"),
                ("health", "/health"),
                ("reports_daily_py", "/reports/daily.py"),
                ("delete_users_by_id", "DELETE /users/:id"),
                ("get_users_by_id", "GET /users/:id"),
            ],
        )
        self.assertEqual(
            tools[4]["inputSchema"],
            {
                "type": "object",
                "properties": {
                    "path": {
                        "type": "object",
                        "properties": {"id": {"type": "string"}},
                        "required": ["id"],
                        "additionalProperties": False,
                    },
                    "query": {"type": "object"},
                },
                "required": ["path"],
                "additionalProperties": False,
            },
        )
        self.assertNotIn("annotations", tools[4])
        health = tools[1]["inputSchema"]
        self.assertEqual(sorted(health["properties"]), ["body", "method", "query"])
        self.assertEqual(sorted(health["properties"]["method"]["enum"]), ["DELETE", "GET", "PATCH", "POST", "PUT"])
        self.assertFalse(health.get("required"))
        logged = [line.strip() for line in server.logs().splitlines()]
        self.assertIn("MCP  delete_users_by_id  →  DELETE /users/:id", logged)
        self.assertIn("MCP  health  →  * /health", logged)

    def test_03_exclude_offers_only_what_has_an_entry(self):
        server = self.start(
            {
                "mcp.json": {"default": "exclude", "tools": {"a": True}},
                "a": sh("echo a"),
                "b": sh("echo b"),
                "sub/GET": "x",
                "sub/HEAD": "x",
                "sub/POST": "x",
                "sub/mcp.json": {"tools": {"GET": {}, "HEAD": True, "POST": False}},
                "sub/deeper/GET": "x",
            }
        )
        self.assertEqual(server.names(), ["a", "get_sub", "head_sub"])
        self.assertEqual(server.outcome("head_sub"), (False, 200, ""))

    def test_04_false_leaves_a_handler_out(self):
        server = self.start({"mcp.json": {"default": "include", "tools": {"a": False}}, "a": sh("echo a"), "b": sh("echo b")})
        self.assertEqual(server.names(), ["b"])
        for name in ["a", "nope"]:
            self.assertEqual(server.call(name)["error"], {"code": -32602, "message": f"Unknown tool: {name}"})
        self.assertEqual(server.request("GET", "/a")[2], b"a\n")

    def test_06_an_entry_replaces_what_the_route_would_say(self):
        # Values that some JSON libraries change on the way through.
        body = {
            "type": "object",
            "properties": {"name": {"type": "string", "default": "é\u2028/", "examples": ["5", 1.5, True, None, 0]}, "any": {}},
            "required": ["name"],
            "enum": [],
        }
        why = {"type": "object", "properties": {"X-Why": {"type": "string"}}, "required": ["X-Why"]}
        query = {"type": "object", "properties": {"n": {"type": "integer", "minimum": 0}}, "required": ["n"]}
        server = self.start(
            {
                "mcp.json": {
                    "default": "exclude",
                    "tools": {
                        "run": {"method": "PUT", "contentType": "text/csv", "query": query},
                        "show": {"method": "GET"},
                        "any": {"body": {}, "query": False},
                    },
                },
                "run": REPORT,
                "show": REPORT,
                "any": REPORT,
                "users/:id/POST": REPORT,
                "users/:id/DELETE": REPORT,
                "users/:id/mcp.json": {
                    "tools": {
                        "POST": {
                            "name": "rename",
                            "title": "Rename",
                            "description": "Rename a user: “new” name.",
                            "path": {"type": "object", "properties": {"id": {"type": "integer"}}, "description": "Who"},
                            "query": False,
                            "headers": why,
                            "body": body,
                            "annotations": {"idempotentHint": True, "destructiveHint": False},
                        },
                        "DELETE": {"body": True, "query": False},
                    }
                },
            }
        )
        tools = {tool["name"]: tool for tool in server.tools()}
        self.assertEqual(sorted(tools), ["any", "delete_users_by_id", "rename", "run", "show"])
        self.assertEqual(
            tools["rename"],
            {
                "name": "rename",
                "title": "Rename",
                "description": "Rename a user: “new” name.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "path": {
                            "type": "object",
                            "properties": {"id": {"type": "integer"}},
                            "description": "Who",
                            "required": ["id"],
                            "additionalProperties": False,
                        },
                        "headers": why,
                        "body": body,
                    },
                    "required": ["path", "headers", "body"],
                    "additionalProperties": False,
                },
                "annotations": {"idempotentHint": True, "destructiveHint": False},
            },
        )
        groups = {name: (sorted(tool["inputSchema"]["properties"]), tool["inputSchema"].get("required", [])) for name, tool in tools.items()}
        self.assertEqual(groups["run"], (["body", "query"], ["query"]))
        self.assertEqual(groups["show"], (["query"], []))
        self.assertEqual(groups["any"], (["body", "method"], ["body"]))
        self.assertEqual(groups["delete_users_by_id"], (["body", "path"], ["path"]))

        def given(name, arguments):
            return json.loads(server.call(name, arguments)["content"][0]["text"])

        renamed = given("rename", {"path": {"id": 7}, "headers": {"X-Why": "typo"}, "body": {"name": "Ada"}})
        self.assertEqual((renamed["PARAM_ID"], renamed["HTTP_X_WHY"], json.loads(renamed["input"])), ("7", "typo", {"name": "Ada"}))
        run = given("run", {"query": {"n": 1.5}, "body": "a,b"})
        self.assertEqual((run["REQUEST_METHOD"], run["CONTENT_TYPE"], run["input"], run["QUERY_N"]), ("PUT", "text/csv", "a,b", "1.5"))

    def test_07_tools_that_share_a_name_or_have_one_too_long_are_left_out(self):
        long = "x" * 65
        server = self.start({"mcp.json": INCLUDE, "a_b/GET": "x", "a/b/GET": "x", "c": sh("true"), long: sh("true")})
        self.assertEqual(server.names(), ["c"])
        problems = [line for line in server.logs().splitlines() if "[" not in line]
        for pattern in ["/a/b", "/a_b", "/" + long]:
            self.assertTrue(any(pattern in line for line in problems), (pattern, problems))

    # Calls

    def test_08_a_call_gives_the_handler_what_the_same_http_request_does(self):
        server = self.start({"mcp.json": INCLUDE, "users/:user-id/a b/POST": REPORT})
        cases = [
            ({"name": "Ada ü 😀"}, "application/json"),
            ("plain ü\n", "text/plain; charset=utf-8"),
            ([1, "2", None, {}, []], "application/json"),
        ]
        for body, content_type in cases:
            arguments = {"path": {"user-id": "a/b ü?&+%41"}, "query": {"per-page": 20, "tag": ["x", "y&z+ é"], "on": True}, "body": body}
            is_error, status, text = server.outcome("post_users_by_user-id_a_b", arguments)
            self.assertEqual((is_error, status), (False, 200), text)
            over_mcp = json.loads(text)
            # Percent-encoding and JSON may be written in more than one way; the handler sees one meaning.
            sent = over_mcp["input"]
            self.assertEqual(sent if isinstance(body, str) else json.loads(sent), body)
            self.assertEqual(over_mcp["CONTENT_LENGTH"], str(len(sent.encode())))
            self.assertEqual(over_mcp["CONTENT_TYPE"], content_type)
            target = over_mcp["REQUEST_URI"]
            _, _, data = server.request("POST", target, body=sent, headers={"Content-Type": content_type})
            over_http = json.loads(data)
            for each in (over_mcp, over_http):
                each["REMOTE_ADDR"] = each["REMOTE_ADDR"].rsplit(":", 1)[0]
            self.assertEqual(over_mcp, over_http)
            self.assertEqual(over_mcp["PARAM_USER_ID"], "a/b ü?&+%41")
            self.assertEqual((over_mcp["QUERY_PER_PAGE"], over_mcp["QUERY_TAG"], over_mcp["QUERY_ON"]), ("20", "x", "true"))
            self.assertEqual(over_mcp["QUERY_STRING"].count("tag="), 2)

    def test_08_the_headers_of_the_message_are_not_passed_on(self):
        server = self.start({"mcp.json": {"default": "include", "tools": {"any": {"headers": {"type": "object"}}}}, "any": REPORT})
        status, answer = server.post(message(1, "tools/call", {"name": "any", "arguments": {"headers": {"X-Mine": 5}}}), {"X-Other": "1"})
        given = json.loads(answer["result"]["content"][0]["text"])
        self.assertEqual({name: value for name, value in given.items() if name.startswith("HTTP_")}, {"HTTP_X_MINE": "5"})
        self.assertEqual((given["CONTENT_TYPE"], given["CONTENT_LENGTH"], given["QUERY_STRING"], given["input"]), ("", "", "", ""))

    def test_08_large_bodies_and_output(self):
        server = self.start({"mcp.json": INCLUDE, "echo": sh("cat")})
        body = "0123456789é" * 30_000
        self.assertEqual(server.outcome("echo", {"body": body}), (False, 200, body))

    def test_09_a_handler_of_all_methods(self):
        server = self.start({"mcp.json": INCLUDE, "any": REPORT})
        for arguments, method in [(None, "GET"), ({}, "GET"), ({"body": ""}, "POST"), ({"body": None}, "POST"), ({"method": "DELETE"}, "DELETE")]:
            given = json.loads(server.call("any", arguments)["content"][0]["text"])
            self.assertEqual(given["REQUEST_METHOD"], method, arguments)
        self.assertEqual(json.loads(server.call("any", {"body": None})["content"][0]["text"])["input"], "null")

    def test_10_exit_codes_and_a_handler_that_cannot_start(self):
        server = self.start(
            {
                "mcp.json": INCLUDE,
                "one": sh("echo bad; echo log >&2; exit 1"),
                "two": sh("echo broken >&2; exit 2"),
                "quiet": sh("true"),
                "missing": "#!/no/such/interpreter\n",
            }
        )
        self.assertEqual(server.outcome("one"), (True, 400, "bad\n"))
        self.assertEqual(server.outcome("two"), (True, 500, "broken\n"))
        self.assertEqual(server.outcome("quiet"), (False, 200, ""))
        is_error, status, text = server.outcome("missing")
        self.assertEqual((is_error, status, json.loads(text)["error"]), (True, 502, "exec_failed"))

    def test_10_a_timeout(self):
        # The shell's own child outlives it, and must not hold up the answer.
        server = self.start({"mcp.json": INCLUDE, "slow": sh("sleep 20 & wait")}, timeout_seconds=1)
        started = time.time()
        is_error, status, text = server.outcome("slow")
        self.assertLess(time.time() - started, 5)
        self.assertEqual((is_error, status, json.loads(text)), (True, 504, {"error": "handler_timeout", "timeout_seconds": 1}))

    def test_10_static_handlers_and_output_that_is_not_text(self):
        data = bytes([0x89, 0x50, 0x4E, 0x47, 0xFF, 0x00, 0x0A])
        server = self.start(
            {
                "mcp.json": INCLUDE,
                "page/GET": "\ufeffhéllo\r\n",
                "raw/GET": data,
                "out": "#!/usr/bin/env python3\nimport sys\nsys.stdout.buffer.write(bytes([255, 0]))\n",
            }
        )
        self.assertEqual(server.outcome("get_page"), (False, 200, "\ufeffhéllo\r\n"))
        for name, uri, expected in [("get_raw", "fsrouter:/raw", data), ("out", "fsrouter:/out", b"\xff\x00")]:
            (item,) = server.call(name)["content"]
            self.assertEqual((item["type"], item["resource"]["uri"]), ("resource", uri))
            self.assertEqual(item["resource"]["mimeType"], "application/octet-stream")
            self.assertEqual(base64.b64decode(item["resource"]["blob"], validate=True), expected)

    def test_11_arguments_that_do_not_fit_are_reported_and_nothing_runs(self):
        server = self.start(
            {
                "mcp.json": INCLUDE,
                "users/:id/POST": sh("touch ran"),
                "users/:id/mcp.json": {"tools": {"POST": {"body": {"type": "object"}, "headers": {"type": "object"}}}},
                "any": sh("touch ran"),
            }
        )
        path = {"id": "1"}
        wrong = [
            (None, "path.id"),
            ({}, "path.id"),
            ({"body": {}}, "path.id"),
            ({"path": {}, "body": {}}, "path.id"),
            ({"id": "1"}, "id"),
            ({"path": "1", "body": {}}, "path"),
            ({"path": {"id": None}, "body": {}}, "path.id"),
            ({"path": {"id": ["1"]}, "body": {}}, "path.id"),
            ({"path": {"id": "1", "x": "2"}, "body": {}}, "x"),
            ({"path": path}, "body"),
            ({"path": path, "body": {}, "query": []}, "query"),
            ({"path": path, "body": {}, "query": {"a": {}}}, "a"),
            ({"path": path, "body": {}, "query": {"a": [None]}}, "a"),
            ({"path": path, "body": {}, "headers": {"Content-Type": "x"}}, "Content-Type"),
            ({"path": path, "body": {}, "headers": {"X-A": "a\r\nb"}}, "X-A"),
            ({"path": path, "body": {}, "headers": {"X A": "b"}}, "X A"),
            ({"path": path, "body": {}, "method": "PUT"}, "method"),
        ]
        for arguments, named in wrong:
            with self.subTest(arguments=arguments):
                is_error, status, text = server.outcome("post_users_by_id", arguments)
                report = json.loads(text)
                self.assertEqual((is_error, status, report["error"], sorted(report)), (True, None, "invalid_arguments", ["error", "message"]))
                self.assertIn(named, report["message"])
        for arguments in [{"method": "HEAD"}, {"method": "get"}, {"headers": {}}]:
            self.assertEqual(json.loads(server.outcome("any", arguments)[2])["error"], "invalid_arguments")
        self.assertEqual(list(server.route_dir.rglob("ran")), [])

    def test_12_a_parameter_value_reaches_neither_another_handler_nor_another_segment(self):
        server = self.start(
            {
                "mcp.json": INCLUDE,
                "users/:id/GET": REPORT,
                "users/admin/GET": sh("echo admin"),
                "users/admin/mcp.json": {"tools": {"GET": False}},
                "users/new/POST": "x",
            }
        )
        for value in ["", ".", "..", "../admin", "a/../b", "..\\b", "a\0b"]:
            with self.subTest(value=value):
                is_error, status, text = server.outcome("get_users_by_id", {"path": {"id": value}})
                self.assertEqual((is_error, status, json.loads(text)["error"]), (True, None, "invalid_arguments"))
        for value in ["admin", "new"]:
            with self.subTest(value=value):
                is_error, status, text = server.outcome("get_users_by_id", {"path": {"id": value}})
                self.assertEqual((is_error, status, json.loads(text)), (True, 404, {"error": "not_found", "path": f"/users/{value}"}))
        for value in ["1?x=2#/%2e", "a/b", "ü 😀", "$(id)`'\"\\", "a+b"]:
            with self.subTest(value=value):
                given = json.loads(server.outcome("get_users_by_id", {"path": {"id": value}})[2])
                self.assertEqual((given["PARAM_ID"], given["QUERY_STRING"]), (value, ""))
        self.assertEqual(server.request("GET", "/users/admin")[2], b"admin\n")

    # Validation

    def test_13_an_invalid_file_stops_startup(self):
        def entry(tool):
            return {"default": "include", "tools": {"run": tool}}

        def schema(**properties):
            return {"type": "object", "properties": properties}

        wrong = [
            "",
            "[]",
            '{"default": "include"} x',
            b'{"default": "include", "name": "\xff"}',
            {},
            {"default": "all"},
            {"default": True},
            {**INCLUDE, "tolls": {}},
            {**INCLUDE, "name": 5},
            {**INCLUDE, "tools": []},
            {**INCLUDE, "tools": {"rnu": False}},
            {**INCLUDE, "tools": {"../run": False}},
            {**INCLUDE, "tools": {"mcp.json": True}},
            {**INCLUDE, "tools": {"sub": True}},
            entry("yes"),
            entry(None),
            entry({"nmae": "x"}),
            entry({"name": "a b"}),
            entry({"name": "x" * 65}),
            entry({"name": "ok\n"}),
            entry({"description": 5}),
            entry({"query": {"type": "string"}}),
            entry({"query": True}),
            entry({"query": {"type": "object", "required": "n"}}),
            entry({"body": "text"}),
            entry({"path": schema(id={})}),
            entry({"headers": schema(**{"content-TYPE": {}})}),
            entry({"method": "FETCH"}),
            entry({"annotations": []}),
        ]
        trees = [self.tree({"mcp.json": content, "run": sh("true"), "sub/GET": "x"}) for content in wrong]
        with ThreadPoolExecutor(4) as pool:
            for content, routes, (code, output) in zip(wrong, trees, pool.map(self.run_until_exit, trees)):
                with self.subTest(content=content):
                    self.assertNotEqual(code, 0)
                    self.assertIn(str(routes / "mcp.json"), output)

    def test_13_the_log_names_every_invalid_file(self):
        routes = self.tree(
            {
                "mcp.json": INCLUDE,
                "a/GET": "x",
                "a/mcp.json": INCLUDE,
                "b/GET": "x",
                "b/mcp.json": {"tools": {"GET": {"method": "GET"}}},
                "c/GET": "x",
                "c/mcp.json": {"tools": {"GET": {}}},
            }
        )
        code, output = self.run_until_exit(routes)
        self.assertNotEqual(code, 0)
        self.assertIn(str(routes / "a/mcp.json"), output)
        self.assertIn(str(routes / "b/mcp.json"), output)
        self.assertNotIn(str(routes / "c/mcp.json"), output)

    def test_14_15_edits_show_in_the_next_request(self):
        server = self.start({"a": sh("echo a"), "sub/GET": "x", "sub/POST": "x"})
        routes = server.route_dir
        self.assertEqual(server.request("POST", "/mcp.json", body="{}")[0], 404)
        put(routes, "mcp.json", INCLUDE)
        self.assertEqual(server.names(), ["a", "get_sub", "post_sub"])
        put(routes, "sub/mcp.json", {"tools": {"POST": False}})
        self.assertEqual(server.call("post_sub")["error"]["message"], "Unknown tool: post_sub")
        self.assertEqual(server.names(), ["a", "get_sub"])

        put(routes, "sub/mcp.json", '{"tools": ')
        self.assertEqual(server.names(), ["a"])
        self.assertEqual(server.names(), ["a"])
        self.assertEqual(server.logs().count(str(routes / "sub/mcp.json")), 1, "logged once, not for each request")
        self.assertEqual(server.request("POST", "/sub")[2], b"x")

        # On disk, but not a route until the next start.
        put(routes, "sub/PUT", "x")
        put(routes, "sub/mcp.json", {"tools": {"PUT": {"name": "later"}}})
        self.assertEqual(server.names(), ["a", "get_sub", "post_sub"])

        put(routes, "mcp.json", {"default": "maybe"})
        for method, params in [("tools/list", {}), ("tools/call", {"name": "a"})]:
            error = server.ask(method, params)["error"]
            self.assertEqual(error["code"], -32603)
            self.assertIn("mcp.json", error["message"])
        self.assertIn("result", server.ask("server/discover"))
        self.assertEqual(server.request("GET", "/a")[2], b"a\n")
        (routes / "mcp.json").unlink()
        self.assertEqual(server.request("GET", "/mcp.json")[0], 404)

    # HTTP

    def test_16_get_returns_the_file_and_post_speaks_mcp(self):
        server = self.start({"mcp.json": INCLUDE, "sub/GET": "x", "sub/mcp.json": {}})
        self.assertEqual(json.loads(server.request("GET", "/mcp.json")[2]), INCLUDE)
        for method, headers in [("DELETE", {}), ("GET", {"Accept": "text/event-stream"})]:
            status, answered, _ = server.request(method, "/mcp.json", headers=headers)
            self.assertEqual((status, "POST" in answered.get("Allow", "")), (405, True))
        self.assertEqual(server.request("POST", "/sub/mcp.json", body="x")[2], b"{}")
        self.assertEqual(server.post({"jsonrpc": "2.0", "method": "notifications/whatever"}), (202, None))

    def test_17_a_page_on_another_host_cannot_call_tools(self):
        server = self.start({"mcp.json": INCLUDE})
        for origin in ["http://example.com:8080", "null", "http://127.example.com", "http://localhost.example.com", "http://127.0.0.1.example.com"]:
            self.assertEqual(server.post(message(1, "tools/list"), {"Origin": origin})[0], 403, origin)
        for origin in ["http://localhost:3000", "http://127.0.0.1", "http://[::1]:80", "https://LOCALHOST"]:
            self.assertEqual(server.post(message(1, "tools/list"), {"Origin": origin})[0], 200, origin)

    def test_19_discovery(self):
        server = self.start({"mcp.json": {**INCLUDE, "name": "mine", "instructions": "Notes."}})
        result = server.ask("server/discover")["result"]
        self.assertTrue(result["instructions"].startswith(SENTENCE))
        self.assertTrue(result["instructions"].endswith("Notes."))
        self.assertIn(REVISION, result["supportedVersions"])
        self.assertEqual(result["capabilities"], {"tools": {}})
        self.assertEqual(result["_meta"][META + "serverInfo"], {"name": "mine", "version": "1.0.0"})
        listed = server.ask("tools/list")["result"]
        self.assertEqual(listed["tools"], [])
        for each in (result, listed):
            self.assertEqual((each["resultType"], each["ttlMs"], each["cacheScope"]), ("complete", 0, "private"))

    def test_19_the_errors_that_mcp_defines(self):
        server = self.start({"mcp.json": INCLUDE, "hi": sh("echo hi")})
        listing = message(1, "tools/list")
        old = {**CLIENT, META + "protocolVersion": "1900-01-01"}

        def outcome(content, headers=None):
            status, answer = server.post(content, headers)
            return status, answer["error"]["code"]

        self.assertEqual(outcome(message(1, "prompts/list")), (404, -32601))
        self.assertEqual(outcome(message(1, "ping")), (404, -32601))
        self.assertEqual(outcome(message(1, "tools/call", {"name": "hi", "arguments": []})), (200, -32602))
        self.assertEqual(outcome(listing, {"Mcp-Method": "tools/call"}), (400, -32020))
        self.assertEqual(outcome(listing, {"Mcp-Method": None}), (400, -32020))
        self.assertEqual(outcome(listing, {"MCP-Protocol-Version": None}), (400, -32020))
        self.assertEqual(outcome(listing, {"MCP-Protocol-Version": "2025-11-25"}), (400, -32020))
        self.assertEqual(outcome(message(1, "tools/call", {"name": "hi"}), {"Mcp-Name": "ho"}), (400, -32020))
        self.assertEqual(outcome({**listing, "params": {"_meta": old}}, {"MCP-Protocol-Version": "1900-01-01"}), (400, -32022))
        self.assertEqual(outcome({**listing, "params": {}}), (400, -32602))
        self.assertEqual(outcome({**listing, "id": None}), (400, -32600))
        self.assertEqual(outcome([listing]), (400, -32600))
        self.assertEqual(outcome("{"), (400, -32700))
        _, answer = server.post({**listing, "id": "text-id"})
        self.assertEqual(answer["id"], "text-id")
        # A name that a header can hold only when it is encoded.
        encoded = f"=?base64?{base64.b64encode('ü'.encode()).decode()}?="
        _, answer = server.post(message(1, "tools/call", {"name": "ü"}), {"Mcp-Name": encoded})
        self.assertEqual(answer["error"]["message"], "Unknown tool: ü")

    def test_earlier_clients_over_http(self):
        """MCP.md §6.1, a SHOULD."""
        server = self.start({"mcp.json": INCLUDE, "hi": sh("echo hi")})

        def ask(version, method, params=None):
            content = {"jsonrpc": "2.0", "id": 1, "method": method, **({"params": params} if params else {})}
            status, answer = server.post(content, {"MCP-Protocol-Version": version, "Mcp-Method": None, "Mcp-Name": None})
            self.assertEqual(status, 200, answer)
            return answer

        for asked, given in [*((each, each) for each in EARLIER), ("2024-11-05", EARLIER[0])]:
            result = ask(None, "initialize", {"protocolVersion": asked, "capabilities": {}, "clientInfo": {"name": "x", "version": "1"}})["result"]
            self.assertEqual((result["protocolVersion"], result["capabilities"], result["serverInfo"]["name"]), (given, {"tools": {}}, "fsrouter"))
            self.assertTrue(result["instructions"].startswith(SENTENCE))
        for version in EARLIER:
            self.assertEqual(ask(version, "ping")["result"], {})
            self.assertEqual([tool["name"] for tool in ask(version, "tools/list")["result"]["tools"]], ["hi"])
            self.assertEqual(ask(version, "tools/call", {"name": "hi"})["result"]["content"][0]["text"], "hi\n")
            self.assertEqual(ask(version, "prompts/list")["error"]["code"], -32601)
        status, _ = server.post({"jsonrpc": "2.0", "method": "notifications/initialized"}, {"MCP-Protocol-Version": EARLIER[0], "Mcp-Method": None})
        self.assertEqual(status, 202)

    def test_a_client_that_goes_away_stops_its_call(self):
        """MCP.md §6, a SHOULD, and some HTTP libraries do not notice."""
        server = self.start({"mcp.json": INCLUDE, "slow": sh("touch began; sleep 1.5; touch ended")})
        body = json.dumps(message(1, "tools/call", {"name": "slow"}))
        connection = base.http.client.HTTPConnection("127.0.0.1", server.port)
        headers = {"MCP-Protocol-Version": REVISION, "Mcp-Method": "tools/call", "Mcp-Name": "slow"}
        connection.request("POST", "/mcp.json", body=body, headers=headers)
        self.wait_for(server.route_dir / "began")
        connection.close()
        time.sleep(2)
        if (server.route_dir / "ended").exists():
            self.skipTest("the handler ran on after its client left")

    def wait_for(self, path: Path):
        deadline = time.time() + 10
        while not path.exists():
            self.assertLess(time.time(), deadline, f"{path} did not appear")
            time.sleep(0.02)

    # stdio

    def open_stdio(self, routes: Path, **env: str) -> subprocess.Popen:
        given = {**os.environ, "ROUTE_DIR": str(routes), "MCP_STDIO": "1", "COMMAND_TIMEOUT": "30", **env}
        errors = tempfile.TemporaryFile()
        self.addCleanup(errors.close)
        process = subprocess.Popen(
            self.command, cwd=str(self.command_cwd), env=given, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, bufsize=0
        )
        process.errors = lambda: os.pread(errors.fileno(), os.fstat(errors.fileno()).st_size, 0).decode("utf-8", "replace")
        process.pending = b""

        def stop():
            if process.poll() is None:
                process.kill()
            process.wait()
            process.stdin.close()
            process.stdout.close()

        self.addCleanup(stop)
        return process

    @staticmethod
    def send(process: subprocess.Popen, *messages):
        for each in messages:
            line = each if isinstance(each, str) else json.dumps(each, ensure_ascii=False)
            process.stdin.write(line.encode() + b"\n")

    def receive(self, process: subprocess.Popen, count: int = 1) -> list[dict]:
        """The next `count` answers. Every line must be a message."""
        deadline = time.time() + 20
        while process.pending.count(b"\n") < count:
            ready, _, _ = select.select([process.stdout], [], [], max(0, deadline - time.time()))
            data = os.read(process.stdout.fileno(), 65536) if ready else b""
            if not data:
                self.fail(f"expected {count} answers, got {process.pending!r}\n{process.errors()}")
            process.pending += data
        *lines, process.pending = process.pending.split(b"\n", count)
        return [json.loads(line) for line in lines]

    def test_18_over_stdio(self):
        routes = self.tree(
            {
                "mcp.json": INCLUDE,
                "any": REPORT,
                "noisy": sh("echo loud >&2; cat; echo done"),
                "slow": sh("sleep 1; echo slow"),
            }
        )
        process = self.open_stdio(routes, LISTEN_ADDR="127.0.0.1:1")
        self.send(process, message(1, "server/discover"))
        (answer,) = self.receive(process)
        self.assertTrue(answer["result"]["instructions"].startswith(SENTENCE))
        self.send(process, message(2, "tools/list"), "", message("three", "tools/call", {"name": "any", "arguments": {"body": "a\u2028b 😀"}}))
        answers = {answer["id"]: answer for answer in self.receive(process, 2)}
        self.assertEqual([tool["name"] for tool in answers[2]["result"]["tools"]], ["any", "noisy", "slow"])
        given = json.loads(answers["three"]["result"]["content"][0]["text"])
        self.assertEqual(given["input"], "a\u2028b 😀")
        self.assertEqual([given["REMOTE_ADDR"], given["SERVER_NAME"], given["SERVER_PORT"]], ["", "", ""])
        # A handler does not read the server's input.
        self.send(process, message(4, "tools/call", {"name": "noisy"}), message(5, "prompts/list"))
        answers = {answer["id"]: answer for answer in self.receive(process, 2)}
        self.assertEqual(answers[4]["result"]["content"][0]["text"], "done\n")
        self.assertEqual(answers[5]["error"]["code"], -32601)
        self.send(process, {"jsonrpc": "2.0", "id": 6, "method": "tools/list"})
        (answer,) = self.receive(process)
        self.assertEqual(answer["error"]["code"], -32602)
        self.assertIn(REVISION, answer["error"]["message"])
        self.send(process, "nonsense", {"jsonrpc": "2.0", "method": "notifications/whatever"})
        (answer,) = self.receive(process)
        self.assertEqual((answer["error"]["code"], answer.get("id")), (-32700, None))
        # Calls run at the same time, and one that is running when the input ends is still answered.
        self.send(process, message(7, "tools/call", {"name": "slow"}), message(8, "tools/call", {"name": "noisy"}))
        process.stdin.close()
        self.assertEqual([answer["id"] for answer in self.receive(process, 2)], [8, 7])
        self.assertEqual(process.wait(timeout=10), 0)
        self.assertEqual(process.pending + process.stdout.read(), b"")
        errors = process.errors()
        for line in [SENTENCE, "loud", "MCP  any  →  * /any"]:
            self.assertIn(line, errors)

    def test_18_the_end_of_input_ends_the_server(self):
        routes = self.tree({"mcp.json": INCLUDE, "long": sh("exec sleep 30")})
        with self.subTest("a long call gets five seconds"):
            process = self.open_stdio(routes)
            self.send(process, message(1, "server/discover"), message(2, "tools/call", {"name": "long"}))
            self.receive(process)
            started = time.time()
            process.stdin.close()
            self.assertEqual(process.wait(timeout=12), 0)
            self.assertGreater(time.time() - started, 3)
        with self.subTest("a client that does not read"):
            put(routes, "big/GET", "x" * 1_000_000)
            process = self.open_stdio(routes)
            self.send(process, message(1, "tools/call", {"name": "get_big"}))
            process.stdin.close()
            self.assertEqual(process.wait(timeout=12), 0)

    def test_18_a_signal_ends_the_server(self):
        routes = self.tree({"mcp.json": INCLUDE, "long": sh("touch began; sleep 7; touch ended")})
        process = self.open_stdio(routes)
        self.send(process, message(1, "server/discover"), message(2, "tools/call", {"name": "long"}))
        self.receive(process)
        self.wait_for(routes / "began")
        process.send_signal(signal.SIGTERM)
        code = process.wait(timeout=10)
        time.sleep(3)
        self.assertFalse((routes / "ended").exists(), "the handler outlived the server")
        if code == -signal.SIGTERM:
            self.skipTest("this runtime cannot catch SIGTERM, so it does not wait for calls and exit with 0")
        self.assertEqual(code, 0)

    def test_18_edits_and_a_deleted_root_file(self):
        routes = self.tree({"mcp.json": INCLUDE, "a": sh("echo a")})
        process = self.open_stdio(routes)
        self.send(process, message(1, "tools/list"))
        self.assertEqual(len(self.receive(process)[0]["result"]["tools"]), 1)
        put(routes, "mcp.json", {"default": "exclude"})
        self.send(process, message(2, "tools/list"))
        self.assertEqual(self.receive(process)[0]["result"]["tools"], [])
        (routes / "mcp.json").unlink()
        self.send(process, message(3, "tools/list"))
        self.assertEqual(self.receive(process)[0]["error"]["code"], -32603)

    def test_earlier_clients_and_a_cancelled_call_over_stdio(self):
        """MCP.md §6 and §6.1, both a SHOULD."""
        routes = self.tree({"mcp.json": INCLUDE, "slow": sh("touch began; sleep 1.5; touch ended")})
        process = self.open_stdio(routes)
        self.send(
            process,
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
        )
        self.assertEqual(self.receive(process)[0]["result"]["protocolVersion"], "2025-06-18")
        self.send(process, {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "slow"}})
        self.wait_for(routes / "began")
        self.send(
            process,
            {"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 2}},
            {"jsonrpc": "2.0", "id": 3, "method": "ping"},
        )
        self.assertEqual(self.receive(process), [{"jsonrpc": "2.0", "id": 3, "result": {}}])
        time.sleep(2)
        self.assertFalse((routes / "ended").exists())
        process.stdin.close()
        self.assertEqual(process.wait(timeout=10), 0)
        self.assertEqual(process.stdout.read(), b"")

    def test_18_the_setting(self):
        code, output = self.run_until_exit(self.tree({"a": sh("true")}), MCP_STDIO="1")
        self.assertNotEqual(code, 0)
        self.assertIn("mcp.json", output)
        code, _ = self.run_until_exit(self.tree({"mcp.json": INCLUDE}), MCP_STDIO="yes")
        self.assertNotEqual(code, 0)


if __name__ == "__main__":
    unittest.main()
