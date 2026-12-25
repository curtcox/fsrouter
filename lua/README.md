# fsrouter (Lua)

fsrouter is a single-user app that runs only on your own computer. See the
[main README](../README.md).

This is a single-file Lua implementation of `fsrouter`.

It needs Lua 5.3 or later, `perl`, and:

- `LuaSocket`
- `LuaSystem`

It supports the same core protocol behavior as the other implementations:

- route discovery from a directory tree
- literal and parameter path matching
- executable handler subprocesses
- static method-file responses
- CGI-style response headers
- request metadata exposed as environment variables
- per-handler execution timeouts

The authoritative protocol reference is `../spec/PROTOCOL.md`.

## Install

On macOS with Homebrew:

```bash
brew install lua luarocks
luarocks install luasocket
luarocks install luasystem
```

Verify that the required modules are available:

```bash
lua -e "assert(require('socket')); assert(require('system')); print('ok')"
```

If your system has multiple Lua versions installed, make sure `luarocks` installs modules for the same `lua` executable you use to run `fsrouter.lua`.

## Run

```bash
lua fsrouter.lua
```

## Quick start

```bash
mkdir -p routes/hello
cat > routes/hello/GET <<'EOF'
#!/bin/sh
printf '{"message":"hello world"}'
EOF
chmod +x routes/hello/GET
lua fsrouter.lua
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
        "command": "lua",
        "args": ["/path/to/fsrouter/lua/fsrouter.lua"],
        "env": {"ROUTE_DIR": "/path/to/routes", "MCP_STDIO": "1"}
      }
    }
  }
  ```

Lua cannot catch `SIGTERM`, so the server then ends with that signal instead of status 0, without waiting for
running calls. MCP calls are killed with it. The end of the input is a clean shutdown.

## Test

From the repository root:

```bash
FSROUTER_IMPL=lua python3 spec/test-suite/run.py
FSROUTER_IMPL=lua python3 spec/test-suite/run.py --mcp
```
