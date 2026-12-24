# fsrouter over MCP

**Version:** 1.0.0

This document defines an optional capability (`PROTOCOL.md` §10.4): the handlers
in a route directory can be called over the
[Model Context Protocol](https://modelcontextprotocol.io/specification/2026-07-28)
(MCP) as well as over HTTP. A handler is written once and does not need to know
which of the two called it.

Base conformance does not require this capability. An implementation that
advertises it MUST follow this document. Where this document is silent, the MCP
specification applies to the messages and `PROTOCOL.md` to the handlers.

Below, a bare § refers to this document, and "PROTOCOL §" to `PROTOCOL.md`.

---

## 1. Overview

A file named `mcp.json` in the root of the route directory turns MCP on. It also
decides what happens to the handlers that no `mcp.json` mentions:

| Root `mcp.json` | A handler that no `mcp.json` mentions |
|---|---|
| `{"default": "include"}` | is an MCP tool, described from its method and path |
| `{"default": "exclude"}` | is ignored by MCP, and is reachable over HTTP only |

An `mcp.json` in any directory describes the handlers directly in that directory:

```text
routes/
  mcp.json          turns MCP on; describes health
  health
  users/
    mcp.json        describes users/GET and users/POST
    GET
    POST
    :id/
      GET           no mcp.json here: a tool only if the default is "include"
      DELETE
```

The files describe handlers; they never create one. Every tool is a handler that
HTTP can already reach, and the directory tree is still the only routing
mechanism (PROTOCOL §1).

### 1.1. Who calls the tools

An MCP client, usually an AI assistant, acts for the one user fsrouter has
(PROTOCOL §1.1). A tool runs as that user, as every handler does, with no
sign-in. With `"default": "include"` the client can call every handler in the
tree. Leaving a handler out (§2.3) decides what the client is offered. It is not
a protection: the same handler still answers over HTTP.

---

## 2. Definition files

### 2.1. Which files count

A definition file is a regular, non-executable file named exactly `mcp.json`,
holding one JSON object in UTF-8. An executable `mcp.json` is an implicit
handler (PROTOCOL §3.1) and nothing more.

- **Root definition file**: the one directly in `ROUTE_DIR`. Without it MCP is
  off, and every other `mcp.json` is an ordinary file.
- **Directory definition file**: one in any other directory that directly
  contains at least one handler. An `mcp.json` in a directory with no handlers
  belongs to some other program. The server MUST NOT read it or report it.

A definition file covers only its own directory. It is not inherited by the
directories below.

A definition file is still a file in the route directory, so `GET /mcp.json`
returns it, as PROTOCOL §4.4 says.

### 2.2. Fields

| Field | Where | Value |
|---|---|---|
| `default` | root only, required | `"include"` or `"exclude"` |
| `name` | root only | The server name given to clients. Default: `fsrouter` |
| `instructions` | root only | Text that tells the client what this server is for |
| `tools` | any | An object that maps a handler's file name to an entry (§2.3) |

A key of `tools` is the name, exactly as on disk, of a handler in the same
directory: a method file such as `GET`, or an implicit handler such as `health`.

### 2.3. Entries

An entry is one of:

- `false`: the handler is not a tool.
- `true`: the handler is a tool, described as in §3.
- an object: the handler is a tool, and each field replaces what §3 would supply.
  Every field is optional.

| Field | Value |
|---|---|
| `name` | The tool's name: 1 to 64 of `A-Z a-z 0-9 _ -` |
| `title` | A name to show to people |
| `description` | What the tool does, for the model that chooses it |
| `path` | JSON Schema of the path parameters (§4.1) |
| `query` | JSON Schema of the query parameters, or `false` for none |
| `headers` | JSON Schema of the request headers a call may set |
| `body` | JSON Schema of the request body, `true` for any, or `false` for none |
| `contentType` | The `CONTENT_TYPE` of a call that has a body |
| `method` | Implicit handlers only: the one method that the tool uses, in uppercase |
| `annotations` | MCP tool annotations, passed on as they are |

`path`, `query` and `headers` are schemas with `"type": "object"`. Every schema
is copied into a larger one (§4.1), so it MUST NOT contain `$ref` or
`x-mcp-header`. This is a rule for whoever writes the file; the server does not
need to look for them.

Example, `routes/users/mcp.json`:

```json
{
  "tools": {
    "GET": {
      "name": "list_users",
      "description": "List the users, newest first.",
      "query": {
        "type": "object",
        "properties": {
          "active": {"type": "boolean", "description": "Only active users"}
        }
      },
      "annotations": {"readOnlyHint": true}
    },
    "POST": {
      "name": "add_user",
      "description": "Add a user and return it with its new id.",
      "query": false,
      "body": {
        "type": "object",
        "properties": {"name": {"type": "string"}},
        "required": ["name"]
      }
    }
  }
}
```

### 2.4. Which handlers are tools

The first line that applies decides:

1. The handler's directory has an invalid definition file (§5): not a tool.
2. The handler's entry is `false`: not a tool.
3. The handler's entry is `true` or an object: a tool.
4. The handler is a `HEAD` or `OPTIONS` method file: not a tool. These describe
   a URL rather than do something.
5. The root file's `default` is `"include"`: a tool.
6. Otherwise: not a tool.

Both executable and static method files are handlers (PROTOCOL §2). Files that
only the filesystem fallback reaches (PROTOCOL §4.4), and directory listings, are
never tools.

---

## 3. Derived descriptions

What an entry does not supply comes from the route itself.

**Name.** For a method file, the method in lowercase, then each segment of the
pattern. For an implicit handler, only the segments. A parameter segment `:id`
becomes `by_id`. The parts are joined with `_`, and every character other than
`A-Z a-z 0-9 _ -` becomes `_`.

| Handler | Derived name |
|---|---|
| `users/GET` | `get_users` |
| `users/:id/DELETE` | `delete_users_by_id` |
| `GET` (at the root) | `get` |
| `health` | `health` |
| `reports/daily.py` | `reports_daily_py` |

**Description.** The method and the pattern, such as `GET /users/:id`, or only
the pattern for an implicit handler.

**Inputs.** `path` accepts a string for each parameter. `query` accepts any
object. `headers` is not offered. `body` is `true` for `POST`, `PUT`, `PATCH`
and implicit handlers, and `false` for other methods. An implicit handler whose
entry has a `method` is treated as a method file of that method.

**Annotations.** None. The server cannot know that a `GET` file changes nothing,
so it MUST NOT say so.

### 3.1. Names that do not work

Two tools cannot have the same name, and a name is at most 64 characters, which
is the limit of some clients. When tools share a name, or a derived name is too
long, the server MUST leave out every tool concerned and log their patterns. An
entry with a `name` fixes it.

---

## 4. Calls

A tool call is defined by the HTTP request it stands for, its **equivalent
request**. The handler runs as it would for that request, and the result carries
what the HTTP client would have received. An implementation does not need to
send itself an actual request.

### 4.1. Arguments

The arguments are grouped by the part of the request they fill, so a path
parameter and a query parameter may have the same name:

```json
{
  "path": {"id": "42"},
  "query": {"active": true},
  "body": {"name": "Ada"}
}
```

The server builds the tool's `inputSchema` as an object schema with
`"additionalProperties": false` and one property for each group offered:

| Group | Offered | Required |
|---|---|---|
| `path` | When the pattern has parameters | Always, and so is every parameter in it |
| `query` | Unless `false` | When its schema has a non-empty `required` |
| `headers` | When the entry has it | When its schema has a non-empty `required` |
| `body` | Unless `false` | When the entry supplies a schema, but not when it is `true` |
| `method` | For an implicit handler whose entry has no `method` | Never |

A `body` of `true` becomes a schema that accepts any value.

The `method` argument is one of `GET`, `POST`, `PUT`, `PATCH` and `DELETE`. Its default is
`POST` when the call has a `body`, and `GET` otherwise.

For `users/:id/GET` with no entry, the `inputSchema` is:

```json
{
  "type": "object",
  "properties": {
    "path": {
      "type": "object",
      "properties": {"id": {"type": "string"}},
      "required": ["id"],
      "additionalProperties": false
    },
    "query": {"type": "object"}
  },
  "required": ["path"],
  "additionalProperties": false
}
```

### 4.2. The equivalent request

1. **Method**: that of the method file, or for an implicit handler its entry's
   `method` or the `method` argument.
2. **Path**: the pattern, with each `:name` segment replaced by `path.name`,
   percent-encoded as a single segment.
3. **Query string**: each property of `query` as `key=value`, percent-encoded. An
   array gives the key once for each item, in order.
4. **Headers**: each property of `headers`. `Content-Type` and `Content-Length`
   are not allowed there.
5. **Body**: a string is sent as its UTF-8 bytes. Any other value is sent as
   JSON. `CONTENT_TYPE` is the entry's `contentType`, or else
   `text/plain; charset=utf-8` for a string and `application/json` for the rest.
   `CONTENT_LENGTH` is the number of bytes.

Values in `path`, `query` and `headers` are strings, numbers or booleans, and
`query` also takes arrays of them. Numbers and booleans are written as in JSON.

The handler's environment is that of PROTOCOL §6.2 for this request, with these
clarifications:

- `HTTP_*` variables come only from the `headers` argument. The headers of the
  MCP message itself are not passed on.
- `REMOTE_ADDR`, `SERVER_NAME` and `SERVER_PORT` are those of the HTTP connection
  that carried the MCP message. Over stdio they are empty strings.

`COMMAND_TIMEOUT` applies as usual. `STREAM_AFTER` (PROTOCOL §10.3) does not:
the output is always collected.

### 4.3. Arguments that do not fit

The server MUST check that the arguments have the groups, parameters and value
types that §4.1 and §4.2 call for, and that PROTOCOL §4.1 would accept each path
value. A path value that is empty, `.` or `..` is also refused. Otherwise the
handler is not run, and the result has `isError: true` and this text:

```json
{"error": "invalid_arguments", "message": "path.id is required"}
```

There was no request, so this result has no `fsrouter/status` (§4.4).

The server MAY check the arguments against the written schemas too. It does not
have to, so a handler validates its input as it does for HTTP (PROTOCOL §11).

A tool only ever runs its own handler. If the equivalent request would be routed
anywhere else, the server MUST NOT run any handler, and the result has
`isError: true`, status 404 and the text of PROTOCOL §7.1. This happens because
literal segments win (PROTOCOL §4.2): with both `users/:id/DELETE` and
`users/admin/DELETE`, calling the first with the id `admin` names the second.
The MCP endpoint (§7.1) is not a route, so it plays no part in this.

### 4.4. Results

The result of `tools/call` has:

- `content`: one item that holds the body of the HTTP response, unchanged:

  | Body | Item |
  |---|---|
  | Valid UTF-8, or empty | `text` |
  | Otherwise, with an `image/*` or `audio/*` content type | `image` or `audio` |
  | Otherwise | `resource`, with the bytes as `blob` and `fsrouter:` followed by the request path as `uri` |

  An item's `mimeType` is the content type. Handler output that is not UTF-8 is
  not the JSON that PROTOCOL §5.3.4 labels it as, so there it is
  `application/octet-stream`.

- `isError`: `true` when the HTTP status would have been 400 or higher.
- `_meta`: `{"fsrouter/status": <the HTTP status>}`, along with what MCP itself
  puts there.

So a handler that exits with 1 gives `isError: true`, status 400 and its stdout,
or its stderr if stdout is empty (PROTOCOL §5.3.5). A timeout gives
`isError: true`, status 504 and `{"error": "handler_timeout", ...}`.

A name that is not a tool, including one that is left out, is a protocol error
instead: code `-32602`, message `Unknown tool: <name>`.

---

## 5. Validation and live changes

### 5.1. What is checked

A definition file is **invalid** if any of these is true:

1. It cannot be read, or is not a single JSON object.
2. It has a field that §2.2 or §2.3 does not list for that place, or a value of
   the wrong type. An unknown field is an error so that a misspelled one is
   noticed.
3. It is the root file and has no valid `default`.
4. A key of `tools` names no file in the directory, or a file that is not a
   handler.
5. A `path` schema has properties other than the route's parameters.
6. A `headers` schema has a property `Content-Type` or `Content-Length`, in any
   letter case.

### 5.2. At startup

If a definition file is invalid, the server MUST exit with a non-zero status,
after logging the path and the problem of every invalid file.

Otherwise, after the routes (PROTOCOL §3.3), it MUST log every tool to stderr, in
the order of `tools/list`, as:

    MCP  <TOOL_NAME>  →  <METHOD> <PATTERN>

with `*` as the method of an implicit handler. If MCP is off, it logs nothing
about MCP.

### 5.3. While running

The server MUST answer every MCP request from the definition files as they are at
that moment, without a restart. How it notices a change is up to the
implementation. In particular:

- Creating the root file turns MCP on over HTTP, and deleting it turns MCP off.
- A tool that a file has just left out cannot be called, even by a client that
  still lists it.

An invalid file MUST NOT stop the server or affect HTTP requests. It is logged
once for each change, and until it is fixed:

- **Root file invalid**: `tools/list` and `tools/call` fail with code `-32603` and
  a message that names the file and the problem.
- **Another file invalid**: no handler in its directory is a tool. Falling back
  on the default could offer a handler that the file was meant to leave out.

The routes themselves are still discovered at startup, unless the implementation
also reloads them (PROTOCOL §10.1). While running, an entry for a handler that
exists on disk but is not yet a route is valid and has no effect.

---

## 6. MCP messages

The server implements MCP revision `2026-07-28`, with only the `tools` capability.

| Method | Answer |
|---|---|
| `server/discover` | `capabilities: {"tools": {}}`, and the `instructions` below |
| `tools/list` | Every tool, sorted by pattern and then method, on one page |
| `tools/call` | §4 |
| Any other | Error `-32601` |

- `instructions` is the sentence of PROTOCOL §1.1, followed by the root file's
  `instructions`, if any.
- `serverInfo` has the root file's `name`, and this document's version as
  `version`.
- `ttlMs` is `0` and `cacheScope` is `"private"`, so that clients ask again and
  see live changes. There are no change notifications.
- `supportedVersions` lists `2026-07-28` and any earlier revision that the server
  accepts (§6.1).
- Calls run concurrently (PROTOCOL §8).
- When a client cancels a call, the server SHOULD kill the handler.

### 6.1. Earlier clients

Clients of revisions `2025-11-25` and `2025-06-18` open with an `initialize`
handshake. The server SHOULD accept them, on both transports:

- `initialize` is answered with the requested revision if it is one of these two,
  and otherwise with `2025-11-25`, along with the same capabilities, `serverInfo`
  and `instructions`. No session is created.
- `ping` is answered with an empty result, and `notifications/initialized` is
  accepted.
- `tools/list` and `tools/call` work as above, without the per-request metadata
  that `2026-07-28` requires.

A server that does not accept them SHOULD name `2026-07-28` in its error.

---

## 7. Transports

An implementation of this capability MUST support both transports. The tools,
arguments and results are the same.

### 7.1. HTTP

The endpoint is the URL of the root definition file, on the address the server
already listens on:

    http://127.0.0.1:8080/mcp.json

While MCP is on, requests to that path are handled as follows, before routing:

| Request | Answer |
|---|---|
| `POST` | MCP's Streamable HTTP transport |
| `DELETE`, or `GET` whose `Accept` includes `text/event-stream` | 405, with an `Allow` header |
| Anything else | As without MCP, so `GET` returns the file |

An `mcp.json` in another directory is not an endpoint.

- Each JSON-RPC request is answered with a single `application/json` object. The
  server does not need to support event streams.
- As MCP requires, a `POST` whose `Origin` header is present and names a host
  that is not a loopback address (PROTOCOL §1.1) gets 403. This keeps web pages
  that the user visits from calling tools.
- `ALLOWED_HOSTS` (PROTOCOL §10.2) applies here as everywhere.
- JSON-RPC errors use the HTTP status that MCP gives them, and 200 where it gives
  none.

### 7.2. stdio

With `MCP_STDIO=1` in its environment, the server speaks MCP on its standard
input and output, for clients that start their servers themselves. Then:

- It does not listen on `LISTEN_ADDR`.
- It MUST exit with a non-zero status if there is no root definition file. If the
  file is deleted later, `tools/list` and `tools/call` fail as for an invalid
  root file (§5.3).
- Only MCP messages go to stdout. All logging, including the sentence of
  PROTOCOL §1.1, goes to stderr. A handler never inherits the server's stdin or
  stdout.
- End of input is a request to shut down, handled as in PROTOCOL §9.

If `MCP_STDIO` is not set, or is empty or `0`, the server listens on HTTP as
usual. Any other value than `1` is an error at startup.

A client starts the server in a directory of its own choosing, so `ROUTE_DIR`
should be an absolute path. Many clients take a configuration like this one:

```json
{
  "mcpServers": {
    "my-app": {
      "command": "/path/to/fsrouter",
      "env": {"ROUTE_DIR": "/path/to/routes", "MCP_STDIO": "1"}
    }
  }
}
```

---

## 8. Not included

- **MCP resources and prompts.** Static files that are not method files stay
  HTTP only.
- **Output schemas and structured content.** The server does not interpret
  handler output (PROTOCOL §5.3.4).
- **Progress, change notifications and requests for more input.**
- **MCP authorization.** There is one user and no sign-in (PROTOCOL §1.1).

---

## 9. Checks

The base compliance suite does not cover this capability. An implementation that
advertises it should pass the suite for these checks, which covers both
transports:

    FSROUTER_IMPL=node python3 spec/test-suite/run.py --mcp

| # | Check | Section |
|---|---|---|
| 1 | Without a root `mcp.json`, HTTP behaves exactly as before | §2.1, §7.1 |
| 2 | With `include`, a handler that no file mentions is a tool | §2.4, §3 |
| 3 | With `exclude`, only handlers with an entry are tools | §2.4 |
| 4 | `false` leaves a handler out, and calling it is an unknown tool | §2.4, §4.4 |
| 5 | An `mcp.json` in a directory with no handlers is not read | §2.1 |
| 6 | Entries replace the derived name, description and inputs | §2.3, §3 |
| 7 | Tools that share a name are left out and logged | §3.1 |
| 8 | A call and its equivalent HTTP request give the handler the same method, path, query, parameters and body | §4.2 |
| 9 | An all-methods handler gets `GET` without a body and `POST` with one | §4.1 |
| 10 | Exit codes 0, 1 and 2, and a timeout, give the right `isError`, status and text | §4.4 |
| 11 | A missing or misplaced argument is reported without running the handler | §4.3 |
| 12 | A parameter value cannot reach another handler, or leave its segment | §4.3 |
| 13 | An invalid file stops startup, and the log names it | §5.2 |
| 14 | Edits to a definition file show in the next request | §5.3 |
| 15 | A file that becomes invalid takes away its directory's tools, and HTTP is unaffected | §5.3 |
| 16 | `GET /mcp.json` returns the file, and `POST` speaks MCP | §7.1 |
| 17 | A `POST` with a foreign `Origin` gets 403 | §7.1 |
| 18 | Over stdio, stdout holds only MCP messages, and end of input ends the server | §7.2 |
| 19 | `server/discover` says who fsrouter is for | §6 |
