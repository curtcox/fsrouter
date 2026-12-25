# fsrouter (Node)

fsrouter is a single-user app that runs only on your own computer. See the
[main README](../README.md).

A single-file, dependency-free implementation of `fsrouter` for Node 22 or later. The authoritative
protocol reference is `../spec/PROTOCOL.md`.

## Run

```bash
ROUTE_DIR=./routes LISTEN_ADDR=127.0.0.1:8080 node fsrouter.mjs
```

`ROUTE_DIR`, `LISTEN_ADDR` and `COMMAND_TIMEOUT` work as in the other implementations. These optional
capabilities of the protocol are off unless set:

| Variable | Example | What it does |
|---|---|---|
| `ALLOWED_HOSTS` | `127.0.0.1,localhost` | Answers only requests whose `Host` header names one of these, so that web pages you visit cannot read this server (§10.2) |
| `STREAM_AFTER` | `1` | Passes on a handler's output as it comes once it has run this many seconds (§10.3) |
| `MCP_STDIO` | `1` | Speaks MCP on stdin and stdout instead of listening (§10.4, see below) |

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
        "command": "node",
        "args": ["/path/to/fsrouter/node/fsrouter.mjs"],
        "env": {"ROUTE_DIR": "/path/to/routes", "MCP_STDIO": "1"}
      }
    }
  }
  ```

## Import

```js
import { serve } from './fsrouter.mjs';

const { port, close } = await serve({ routeDir: './routes', listen: '127.0.0.1:0', timeoutSeconds: 30 });
```

Port 0 picks a free port. `log` takes each line that would go to stderr. `allowedHosts` (a list, or text as
in `ALLOWED_HOSTS`) and `streamAfter` turn on those two optional capabilities. `serveStdio({ routeDir })` speaks
MCP on stdin and stdout, or on the streams given as `input` and `output`. Its `closed` resolves when it is done.

## Windows

Windows has no execute bits, so a file that starts with `#!` is a handler there, run by the interpreter
that line names. This is [proposed for the protocol](../docs/proposals/node-and-local-apps.md), and so
far only the tests of an app that uses it have run on Windows. Names cannot contain `:` there, so
parameter directories do not work.

## Test

From the repository root:

```bash
FSROUTER_IMPL=node python3 spec/test-suite/run.py
FSROUTER_IMPL=node python3 spec/test-suite/run.py --mcp
```

```bash
node --test node/fsrouter.test.mjs node/fsrouter.mcp.test.mjs
```
