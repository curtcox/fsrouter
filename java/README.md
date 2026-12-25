# fsrouter (Java)

fsrouter is a single-user app that runs only on your own computer. See the
[main README](../README.md).

This is a JDK-only Java implementation of `fsrouter`.

It mirrors the repository's other implementations:

- route discovery from a directory tree
- literal and parameter path matching
- executable handler subprocesses
- static method-file responses
- CGI-style response headers
- request metadata exposed as environment variables
- per-handler execution timeouts

The authoritative protocol reference is `../spec/PROTOCOL.md`.

## Build

```bash
javac FSRouter.java
```

## Run

```bash
ROUTE_DIR=./routes LISTEN_ADDR=127.0.0.1:8080 COMMAND_TIMEOUT=30 java FSRouter
```

## Quick start

```bash
mkdir -p routes/hello
cat > routes/hello/GET <<'EOF'
#!/bin/sh
printf '{"message":"hello world"}'
EOF
chmod +x routes/hello/GET
javac FSRouter.java
java FSRouter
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

An `mcp.json` in the root of the route directory lets MCP clients, such as an AI
assistant, call the same handlers as tools. They run as you, like everything
here. The smallest file offers every handler:

```json
{"default": "include"}
```

With `"exclude"`, only the handlers that an `mcp.json` in their own directory
lists are offered. [`../spec/MCP.md`](../spec/MCP.md) has every field. Edits
count from the next request on, but new handlers need a restart. A mistake in a
file stops the server from starting, and the log says where it is.

A client connects in one of two ways:

- **HTTP**: give it the URL `http://127.0.0.1:8080/mcp.json` while the server
  runs.
- **stdio**: let it start the server itself. Many clients take a configuration
  like this:

  ```json
  {
    "mcpServers": {
      "my-app": {
        "command": "java",
        "args": ["-cp", "/path/to/fsrouter/java", "FSRouter"],
        "env": {"ROUTE_DIR": "/path/to/routes", "MCP_STDIO": "1"}
      }
    }
  }
  ```

A client that disconnects over HTTP does not stop the handler it called, because
the JDK's HTTP server does not notice. Cancelling a call over stdio stops it.

## Locale

Java passes variables to handlers in the character set of the locale. In a locale
that is not UTF-8, characters such as `ü` reach a handler as `?`, and the server
warns about it at startup. Start it with `LC_ALL=C.UTF-8` to avoid that, for
example in the `env` of the configuration above.

## Test

From the repository root:

```bash
FSROUTER_IMPL=java python3 spec/test-suite/run.py
FSROUTER_IMPL=java python3 spec/test-suite/run.py --mcp
```
