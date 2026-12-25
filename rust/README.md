# fsrouter (Rust)

fsrouter is a single-user app that runs only on your own computer. See the
[main README](../README.md).

This is a Rust implementation of `fsrouter`, the filesystem-driven HTTP server in this repository.

It mirrors the behavior of the Go implementation in `../go`:

- Route discovery from a directory tree
- Literal and parameter path matching
- Executable handler subprocesses
- Static method-file responses
- CGI-style response headers
- Request metadata exposed as environment variables
- Per-handler execution timeouts

The authoritative protocol reference is `../spec/PROTOCOL.md`.

## Build

```bash
cargo build --release
```

## Run

```bash
ROUTE_DIR=./routes LISTEN_ADDR=127.0.0.1:8080 COMMAND_TIMEOUT=30 cargo run --release
```

## Quick start

```bash
mkdir -p routes/hello
cat > routes/hello/GET <<'EOF'
#!/bin/sh
printf '{"message":"hello world"}'
EOF
chmod +x routes/hello/GET
cargo run --release
```

In another terminal:

```bash
curl http://localhost:8080/hello
```

## Configuration

- `ROUTE_DIR`
- `LISTEN_ADDR`
- `COMMAND_TIMEOUT`
- `MCP_STDIO`: `1` to speak MCP on stdin and stdout instead of listening (see below)

## MCP

An `mcp.json` in the root of the route directory lets MCP clients, such as an AI assistant, call the same
handlers as tools. They run as you, like everything here. The smallest file offers every handler:

```json
{"default": "include"}
```

With `"exclude"`, only the handlers that an `mcp.json` in their own directory lists are offered:

```json
{
  "tools": {
    "GET": {"name": "list_users", "description": "List the users, newest first."},
    "DELETE": false
  }
}
```

[`../spec/MCP.md`](../spec/MCP.md) has every field. Edits count from the next request on, but new handlers
need a restart. A mistake in a file stops the server from starting, and the log says where it is.

A client connects in one of two ways:

- **HTTP**: give it the URL `http://127.0.0.1:8080/mcp.json` while the server runs.
- **stdio**: let it start the server itself. Many clients take a configuration like this:

  ```json
  {
    "mcpServers": {
      "my-app": {
        "command": "/path/to/fsrouter/rust/target/release/fsrouter",
        "env": {"ROUTE_DIR": "/path/to/routes", "MCP_STDIO": "1"}
      }
    }
  }
  ```
