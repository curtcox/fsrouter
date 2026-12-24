# Proposals: Node, Windows and local apps

These came out of building a small web app that runs on a person's own computer (Mac, Windows or
Linux), needs nothing but Node, and runs commands for them. Proposals 1 and 2 are built, and
5 to 7 in `node/`.

| # | Proposal | Kind | State |
|---|---|---|---|
| 1 | Keep every path inside the route directory | Fix, spec §4.1, §4.4 | Built in all of them |
| 2 | A Node implementation | New implementation | Built: `node/` |
| 3 | Say what is executable on Windows | Spec §5.1, §5.3.1 | Built in `node/` only |
| 4 | A spelling for parameters that Windows allows | Spec §2 | Proposed |
| 5 | Optionally check the `Host` header | Spec §10.2, optional | Built in `node/` only |
| 6 | Optionally stream handler output | Spec §10.3, optional | Built in `node/` only |
| 7 | Optionally listen on any free port | Spec §6.1.1 | Built in `node/` only |

## 1. Keep every path inside the route directory

A URL should name a file in the route directory and nothing else. In all ten earlier implementations an
encoded slash, a second round of decoding or an absolute path could name one outside it.

fsrouter has one user, on their own computer, who can open those files anyway, so this is about the
mapping being exact rather than about protection. §4.1 and §4.4 now define it, and the compliance suite
checks it.

## 2. A Node implementation

`node/fsrouter.mjs`: one file, no dependencies, Node 22 or later. It passes the shared suite
(`FSROUTER_IMPL=node`), and `node/fsrouter.test.mjs` covers what the suite does not. It can also be
imported, `serve({ routeDir, listen, timeoutSeconds, log })`, so an app can carry a copy of the one file.

## 3. Say what is executable on Windows

§5.1 uses the Unix execute bits and §5.3.1 the system's reading of `#!`. Windows has neither, so today no
handler can run there. Proposed: where a system has no execute bits, a file is executable when it starts
with `#!`, and the server runs the interpreter that line names (`env` is skipped, and only the last part of
the interpreter's path counts). One route tree then works everywhere.

The cost: on Windows a script meant to be downloaded as text would run instead.

## 4. A spelling for parameters that Windows allows

A Windows file name cannot contain `:`, so a repository with `:id/` cannot even be checked out there.
Proposed: also accept `[id]`, meaning the same. A real directory of that name would change its meaning,
so this needs a new major version or a setting.

## 5. Optionally check the `Host` header

Any web page a person visits can send requests to a server on their own computer. A handler can require
a secret header, but static files and listings cannot, and a page can read those by pointing a name it owns
at 127.0.0.1. Proposed: an optional `ALLOWED_HOSTS`, such as `127.0.0.1:8080`; anything else gets 421
Misdirected Request before routing. The default stays as it is.

Built as §10.2. An entry without a port allows any port: the check is about the name, and a server on
port 0 does not know its port in advance.

Everything else can stay in handlers, as §11 says: an app that acts should check `HTTP_ORIGIN` and a token.

## 6. Optionally stream handler output

Output is collected until the handler ends (§11), so a page cannot show the progress of a long command.
The exit code decides the status, which is why. Proposed: a handler that writes for longer than an optional
`STREAM_AFTER` seconds gets status 200 and its output as it comes; a later failure ends the connection.
The app that led to this did without.

Built as §10.3, for an app that shows a long command's output while it runs. A handler that has written
nothing yet keeps its ordinary status, and one whose client leaves runs to its end, as before.

## 7. Optionally listen on any free port

`LISTEN_ADDR=127.0.0.1:0` would let the system pick a port, so two apps never collide. The server has to
say which one it got, in the log or, for an import, as a value.
