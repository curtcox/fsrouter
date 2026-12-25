# fsrouter (Bash)

fsrouter is a single-user app that runs only on your own computer. See the
[main README](../README.md).

This is a single-file Bash implementation of `fsrouter`.

It supports the same core protocol behavior as the other implementations:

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
bash fsrouter.sh
```

## Open on macOS

```bash
bash open.sh <file-or-url>
```

The helper accepts one argument and resolves the route root like this:

- ordinary file: uses the file's parent directory as the route root
- folder: uses the folder itself as the route root
- archive: expands it and uses the extracted root directory
- Git URL: clones or updates the repository and uses the repository root

After resolving the route root, it starts `fsrouter.sh` on a local port in the foreground, streams the server logs to your terminal, opens your browser to the root page, and lets you stop the server with `Ctrl-C`.

## Quick start

```bash
mkdir -p routes/hello
printf '#!/bin/sh\nprintf '\''{"message":"hello world"}'\''\n' > routes/hello/GET
chmod +x routes/hello/GET
bash fsrouter.sh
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
handlers as tools. They run as you, like everything here. The smallest file, `{"default": "include"}`,
offers every handler. With `"exclude"`, only the handlers that an `mcp.json` in their own directory lists
are offered. [`../spec/MCP.md`](../spec/MCP.md) has every field.

A client connects in one of two ways:

- **HTTP**: give it the URL `http://127.0.0.1:8080/mcp.json` while the server runs. This server
  answers one HTTP request at a time.
- **stdio**: let it start the server itself, with `MCP_STDIO=1`. Calls then run at the same time. Many
  clients take a configuration like this:

  ```json
  {
    "mcpServers": {
      "my-app": {
        "command": "bash",
        "args": ["/path/to/fsrouter/bash/fsrouter.sh"],
        "env": {"ROUTE_DIR": "/path/to/routes", "MCP_STDIO": "1"}
      }
    }
  }
  ```

## Test

From the repository root:

```bash
FSROUTER_IMPL=bash python3 spec/test-suite/run.py
FSROUTER_IMPL=bash python3 spec/test-suite/run.py --mcp
```
