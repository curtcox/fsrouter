# fsrouter (Node)

fsrouter is a single-user app that runs only on your own computer. See the
[main README](../README.md).

A single-file, dependency-free implementation of `fsrouter` for Node 22 or later. The authoritative
protocol reference is `../spec/PROTOCOL.md`.

## Run

```bash
ROUTE_DIR=./routes LISTEN_ADDR=127.0.0.1:8080 node fsrouter.mjs
```

`ROUTE_DIR`, `LISTEN_ADDR` and `COMMAND_TIMEOUT` work as in the other implementations. Two optional
capabilities of the protocol are off unless set:

| Variable | Example | What it does |
|---|---|---|
| `ALLOWED_HOSTS` | `127.0.0.1,localhost` | Answers only requests whose `Host` header names one of these, so that web pages you visit cannot read this server (§10.2) |
| `STREAM_AFTER` | `1` | Passes on a handler's output as it comes once it has run this many seconds (§10.3) |

## Import

```js
import { serve } from './fsrouter.mjs';

const { port, close } = await serve({ routeDir: './routes', listen: '127.0.0.1:0', timeoutSeconds: 30 });
```

Port 0 picks a free port. `log` takes each line that would go to stderr. `allowedHosts` (a list, or text as
in `ALLOWED_HOSTS`) and `streamAfter` turn on the two optional capabilities.

## Windows

Windows has no execute bits, so a file that starts with `#!` is a handler there, run by the interpreter
that line names. This is [proposed for the protocol](../docs/proposals/node-and-local-apps.md), and so
far only the tests of an app that uses it have run on Windows. Names cannot contain `:` there, so
parameter directories do not work.

## Test

From the repository root:

```bash
FSROUTER_IMPL=node python3 spec/test-suite/run.py
```

```bash
node --test node/fsrouter.test.mjs
```
