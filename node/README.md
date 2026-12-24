# fsrouter (Node)

fsrouter is a single-user app that runs only on your own computer. See the
[main README](../README.md).

A single-file, dependency-free implementation of `fsrouter` for Node 22 or later. The authoritative
protocol reference is `../spec/PROTOCOL.md`.

## Run

```bash
ROUTE_DIR=./routes LISTEN_ADDR=127.0.0.1:8080 node fsrouter.mjs
```

`ROUTE_DIR`, `LISTEN_ADDR` and `COMMAND_TIMEOUT` work as in the other implementations.

## Import

```js
import { serve } from './fsrouter.mjs';

const { port, close } = await serve({ routeDir: './routes', listen: '127.0.0.1:0', timeoutSeconds: 30 });
```

Port 0 picks a free port. `log` takes each line that would go to stderr.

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
