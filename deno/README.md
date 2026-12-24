# fsrouter (Deno)

fsrouter is a single-user app that runs only on your own computer. See the
[main README](../README.md).

This is a single-file, dependency-free Deno implementation of `fsrouter`.

It supports the same protocol behaviors as the other implementations:

- route discovery from a directory tree
- literal and parameter path matching
- executable handler subprocesses
- static method-file responses
- CGI-style response headers
- request metadata exposed as environment variables
- per-handler execution timeouts

The authoritative protocol reference is `../spec/PROTOCOL.md`.

## Run

```bash
deno run --allow-net --allow-read --allow-run --allow-env fsrouter.ts
```

## Quick start

```bash
mkdir -p routes/hello
cat > routes/hello/GET <<'EOF'
#!/bin/sh
printf '{"message":"hello world"}'
EOF
chmod +x routes/hello/GET
deno run --allow-net --allow-read --allow-run --allow-env fsrouter.ts
```

In another terminal:

```bash
curl http://localhost:8080/hello
```

## Configuration

- `ROUTE_DIR`
- `LISTEN_ADDR`
- `COMMAND_TIMEOUT`
- `MCP_STDIO`: `1` speaks MCP on stdin and stdout instead of listening (see below)

## MCP

An `mcp.json` in the root of the route directory lets MCP clients, such as an AI assistant, call the same
handlers as tools. They run as you, like everything here. The smallest file offers every handler:

```json
{"default": "include"}
```

With `"exclude"`, only the handlers that an `mcp.json` in their own directory lists are offered.
[`../spec/MCP.md`](../spec/MCP.md) has every field. Edits count from the next request on, but new handlers
need a restart. A mistake in a file stops the server from starting, and the log says where it is.

A client connects in one of two ways:

- **HTTP**: give it the URL `http://127.0.0.1:8080/mcp.json` while the server runs.
- **stdio**: let it start the server itself. Many clients take a configuration like this:

  ```json
  {
    "mcpServers": {
      "my-app": {
        "command": "deno",
        "args": ["run", "--allow-net", "--allow-read", "--allow-run", "--allow-env",
                 "/path/to/fsrouter/deno/fsrouter.ts"],
        "env": {"ROUTE_DIR": "/path/to/routes", "MCP_STDIO": "1"}
      }
    }
  }
  ```

## Test

From the repository root, the base suite and the MCP checks:

```bash
FSROUTER_IMPL=deno python3 spec/test-suite/run.py
FSROUTER_IMPL=deno python3 spec/test-suite/run.py --mcp
```
