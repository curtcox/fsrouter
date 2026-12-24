/**
 * fsrouter for Deno: a directory tree is the route table. The behavior is defined by spec/PROTOCOL.md, and
 * that of the MCP support by spec/MCP.md: section numbers that start with "MCP" refer to it.
 */
const HTTP_METHODS = new Set(["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"]);
const SHUTDOWN_MS = 5000;

type MatchResult = {
  node: Node | null;
  params: Record<string, string> | null;
};

class Node {
  literal = new Map<string, Node>();
  param: Node | null = null;
  paramName = "";
  handlers = new Map<string, string>();
  implicitHandler: string | null = null;

  match(segs: string[]): MatchResult {
    const params: Record<string, string> = {};
    let cur: Node = this;
    for (const seg of segs) {
      const literal = cur.literal.get(seg);
      if (literal) {
        cur = literal;
        continue;
      }
      if (cur.param) {
        params[cur.param.paramName] = seg;
        cur = cur.param;
        continue;
      }
      return { node: null, params: null };
    }
    return { node: cur, params };
  }

  handlerFor(method: string): string | null {
    return this.handlers.get(method) ?? (method === "HEAD" ? this.handlers.get("GET") : undefined) ?? this.implicitHandler;
  }
}

type RouteItem = {
  route: string;
  method: string;
  path: string;
  tag: string;
};

/** Where a request came from, and the host it was sent to. Over stdio (MCP §4.2) there is none. */
type Connection = { remoteAddr: Deno.NetAddr | null; host: string } | null;

/** What a handler needs of a `Request`, so that a tool call can stand in for one. */
type HandlerRequest = {
  method: string;
  url: string;
  headers: { get(name: string): string | null | undefined; entries(): Iterable<[string, string]> };
  arrayBuffer(): Promise<ArrayBuffer>;
  /** Only MCP calls can be cancelled. */
  cancelled?: AbortSignal;
};

const textDecoder = new TextDecoder();
const textEncoder = new TextEncoder();

function envOr(key: string, fallback: string): string {
  const value = Deno.env.get(key);
  return value && value.length > 0 ? value : fallback;
}

function parseTimeout(value: string): number {
  const parsed = Number.parseInt(value, 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 30;
}

function normalizeRequestPath(path: string): string[] {
  let collapsed = path.replace(/\/+/g, "/");
  if (!collapsed) {
    collapsed = "/";
  }
  const trimmed = collapsed === "/" ? collapsed : collapsed.replace(/\/$/, "");
  const segs: string[] = [];
  for (const segment of trimmed.split("/")) {
    if (!segment) {
      continue;
    }
    const decoded = decodeURIComponent(segment);
    // An encoded separator can hide a ".." inside one segment.
    if (decoded.includes("\0") || decoded.split(/[\\/]/).includes("..")) {
      throw new Error("invalid path");
    }
    segs.push(decoded);
  }
  return segs;
}

function joinFsPath(base: string, part: string): string {
  if (base.endsWith("/")) {
    return `${base}${part}`;
  }
  return `${base}/${part}`;
}

function joinRoute(prefix: string, seg: string): string {
  return prefix ? `${prefix}/${seg}` : seg;
}

async function buildTree(routeDir: string): Promise<Node> {
  const absDir = await Deno.realPath(routeDir);
  const root = new Node();
  await walkRouteDir(absDir, absDir, root);
  return root;
}

async function walkRouteDir(baseDir: string, currentDir: string, root: Node): Promise<void> {
  for await (const entry of Deno.readDir(currentDir)) {
    const fullPath = joinFsPath(currentDir, entry.name);
    if (entry.isDirectory) {
      await walkRouteDir(baseDir, fullPath, root);
      continue;
    }
    if (!entry.isFile) {
      continue;
    }
    const method = entry.name.toUpperCase();
    if (HTTP_METHODS.has(method)) {
      const parent = currentDir;
      const relativeParent = parent === baseDir ? "" : parent.slice(baseDir.length + 1);
      let cur = root;
      if (relativeParent) {
        for (const seg of relativeParent.split("/")) {
          if (seg.startsWith(":")) {
            if (!cur.param) {
              cur.param = new Node();
              cur.param.paramName = seg.slice(1);
            }
            cur = cur.param;
          } else {
            let next = cur.literal.get(seg);
            if (!next) {
              next = new Node();
              cur.literal.set(seg, next);
            }
            cur = next;
          }
        }
      }
      cur.handlers.set(method, fullPath);
    } else if (await isExecutable(fullPath).catch(() => false)) {
      const relativePath = fullPath === baseDir ? "" : fullPath.slice(baseDir.length + 1);
      let cur = root;
      if (relativePath) {
        for (const seg of relativePath.split("/")) {
          if (seg.startsWith(":")) {
            if (!cur.param) {
              cur.param = new Node();
              cur.param.paramName = seg.slice(1);
            }
            cur = cur.param;
          } else {
            let next = cur.literal.get(seg);
            if (!next) {
              next = new Node();
              cur.literal.set(seg, next);
            }
            cur = next;
          }
        }
      }
      cur.implicitHandler = fullPath;
    }
  }
}

async function isExecutable(path: string): Promise<boolean> {
  return hasExecuteBit(await Deno.stat(path));
}

function hasExecuteBit(info: Deno.FileInfo): boolean {
  if (info.mode != null) {
    return (info.mode & 0o111) !== 0;
  }
  return true;
}

async function collectRoutes(node: Node, prefix: string, items: RouteItem[]): Promise<void> {
  const route = prefix ? `/${prefix}` : "/";
  for (const [method, path] of [...node.handlers.entries()].sort(([a], [b]) => a.localeCompare(b))) {
    let tag = "unknown";
    try {
      tag = (await isExecutable(path)) ? "exec" : "static";
    } catch {
      tag = "unknown";
    }
    items.push({ route, method, path, tag });
  }
  if (node.implicitHandler !== null) {
    items.push({ route, method: "*", path: node.implicitHandler, tag: "exec" });
  }
  for (const seg of [...node.literal.keys()].sort()) {
    await collectRoutes(node.literal.get(seg)!, joinRoute(prefix, seg), items);
  }
  if (node.param) {
    await collectRoutes(node.param, joinRoute(prefix, `:${node.param.paramName}`), items);
  }
}

function printRoutes(routes: RouteItem[], routeDir: string): void {
  console.error(`routes from ${routeDir}:`);
  const items = [...routes];
  items.sort((a, b) => a.route.localeCompare(b.route) || a.method.localeCompare(b.method));
  for (const item of items) {
    console.error(`  ${item.method.padEnd(7)} ${item.route.padEnd(45)} → ${item.path} [${item.tag}]`);
  }
}

function splitHostPort(value: string): { host: string; port: string } {
  if (!value) {
    return { host: "", port: "" };
  }
  if (value.startsWith("[") && value.includes("]")) {
    const end = value.indexOf("]");
    const host = value.slice(1, end);
    const rest = value.slice(end + 1);
    if (rest.startsWith(":")) {
      return { host, port: rest.slice(1) };
    }
    return { host, port: "" };
  }
  const colonCount = [...value].filter((ch) => ch === ":").length;
  if (colonCount === 1) {
    const idx = value.lastIndexOf(":");
    return { host: value.slice(0, idx), port: value.slice(idx + 1) };
  }
  return { host: value, port: "" };
}

function envKey(value: string): string {
  return value.toUpperCase().replace(/-/g, "_");
}

function buildEnv(request: HandlerRequest, params: Record<string, string>, connection: Connection): Record<string, string> {
  const env: Record<string, string> = { ...Deno.env.toObject() };
  const url = new URL(request.url);
  env.REQUEST_METHOD = request.method;
  env.REQUEST_URI = url.pathname + url.search;
  env.REQUEST_PATH = url.pathname;
  env.QUERY_STRING = url.search.startsWith("?") ? url.search.slice(1) : "";
  env.CONTENT_TYPE = request.headers.get("content-type") ?? "";
  env.CONTENT_LENGTH = request.headers.get("content-length") ?? "";
  const remoteAddr = connection?.remoteAddr;
  env.REMOTE_ADDR = remoteAddr ? `${remoteAddr.hostname}:${remoteAddr.port}` : "";

  const hostPort = splitHostPort(connection?.host ?? "");
  env.SERVER_NAME = hostPort.host;
  if (hostPort.port || !connection) {
    env.SERVER_PORT = hostPort.port;
  }

  for (const [key, value] of Object.entries(params)) {
    env[`PARAM_${envKey(key)}`] = value;
  }

  const seenQuery = new Set<string>();
  for (const [key, value] of url.searchParams.entries()) {
    if (seenQuery.has(key)) {
      continue;
    }
    seenQuery.add(key);
    env[`QUERY_${envKey(key)}`] = value;
  }

  const seenHeaders = new Set<string>(["content-type", "content-length"]);
  for (const [key, value] of request.headers.entries()) {
    const lower = key.toLowerCase();
    if (seenHeaders.has(lower)) {
      continue;
    }
    seenHeaders.add(lower);
    env[`HTTP_${key.toUpperCase().replace(/-/g, "_")}`] = value;
  }

  return env;
}

function exitToStatus(code: number): number {
  if (code === 0) {
    return 200;
  }
  if (code === 1) {
    return 400;
  }
  return 500;
}

function responseBody(body: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(body.byteLength);
  copy.set(body);
  return copy.buffer;
}

function jsonResponse(status: number, payload: unknown, method: string, headers: HeadersInit = {}): Response {
  const bodyText = JSON.stringify(payload);
  const initHeaders = new Headers(headers);
  initHeaders.set("content-type", "application/json");
  initHeaders.set("content-length", String(textEncoder.encode(bodyText).length));
  return new Response(method === "HEAD" ? null : bodyText, { status, headers: initHeaders });
}

const children = new Set<Deno.ChildProcess>();

function killChild(child: Deno.ChildProcess): void {
  try {
    child.kill("SIGKILL");
  } catch {
    // It has already ended.
  }
}

async function executeHandler(handlerPath: string, request: HandlerRequest, params: Record<string, string>, timeoutSeconds: number, connection: Connection): Promise<Response> {
  const requestBody = new Uint8Array(await request.arrayBuffer());
  const env = buildEnv(request, params, connection);
  const cwd = handlerPath.includes("/") ? handlerPath.slice(0, handlerPath.lastIndexOf("/")) : ".";

  let child: Deno.ChildProcess;
  try {
    child = new Deno.Command(handlerPath, {
      cwd,
      env,
      stdin: "piped",
      stdout: "piped",
      stderr: "piped",
    }).spawn();
  } catch (error) {
    return jsonResponse(502, { error: "exec_failed", message: error instanceof Error ? error.message : String(error) }, request.method);
  }
  children.add(child);

  const writeInput = async () => {
    const writer = child.stdin.getWriter();
    await writer.write(requestBody);
    await writer.close();
  };
  // A handler may exit without reading its input.
  writeInput().catch(() => {});

  // Rejects without waiting for the pipes: a grandchild may still hold them.
  const stopped = Promise.withResolvers<never>();
  const stop = () => {
    killChild(child);
    stopped.reject(new Error("stopped"));
  };
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    stop();
  }, timeoutSeconds * 1000);
  request.cancelled?.addEventListener("abort", stop);
  if (request.cancelled?.aborted) {
    stop();
  }

  let status: Deno.CommandStatus;
  let stdout: Uint8Array;
  let stderr: Uint8Array;
  try {
    const output = [child.stdout, child.stderr].map(async (stream) => new Uint8Array(await new Response(stream).arrayBuffer()));
    [status, stdout, stderr] = await Promise.race([Promise.all([child.status, output[0], output[1]]), stopped.promise]);
  } catch (error) {
    if (timedOut) {
      return jsonResponse(504, { error: "handler_timeout", timeout_seconds: timeoutSeconds }, request.method);
    }
    return jsonResponse(500, { error: "exec_failed", message: error instanceof Error ? error.message : String(error) }, request.method);
  } finally {
    clearTimeout(timer);
    request.cancelled?.removeEventListener("abort", stop);
    children.delete(child);
  }

  if (stderr.length > 0) {
    console.error(`  [handler stderr] ${textDecoder.decode(stderr).replace(/\n$/, "")}`);
  }

  const body = (stdout.length === 0 && status.code !== 0 && stderr.length > 0) ? stderr : stdout;
  const responseStatus = exitToStatus(status.code);
  const headers = new Headers();
  headers.set("content-type", "application/json");
  headers.set("content-length", String(body.length));
  return new Response(request.method === "HEAD" ? null : responseBody(body), { status: responseStatus, headers });
}

const MIME_TYPES: Record<string, string> = {
  ".html": "text/html", ".htm": "text/html",
  ".css": "text/css", ".js": "application/javascript",
  ".json": "application/json", ".xml": "application/xml",
  ".txt": "text/plain", ".md": "text/plain",
  ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
  ".gif": "image/gif", ".svg": "image/svg+xml", ".ico": "image/x-icon",
  ".pdf": "application/pdf", ".zip": "application/zip",
  ".sh": "text/plain", ".py": "text/plain", ".rb": "text/plain",
};

function mimeTypeFor(path: string): string {
  const dot = path.lastIndexOf(".");
  if (dot === -1) return "application/octet-stream";
  return MIME_TYPES[path.slice(dot).toLowerCase()] ?? "application/octet-stream";
}

async function serveStatic(handlerPath: string, request: HandlerRequest): Promise<Response> {
  try {
    const body = await Deno.readFile(handlerPath);
    const headers = new Headers();
    headers.set("content-type", mimeTypeFor(handlerPath));
    headers.set("content-length", String(body.length));
    return new Response(request.method === "HEAD" ? null : responseBody(body), { status: 200, headers });
  } catch (error) {
    return jsonResponse(500, { error: "static_read_failed", message: error instanceof Error ? error.message : String(error) }, request.method);
  }
}

async function runHandler(handlerPath: string, request: HandlerRequest, params: Record<string, string>, timeoutSeconds: number, connection: Connection): Promise<Response> {
  try {
    if (await isExecutable(handlerPath)) {
      return await executeHandler(handlerPath, request, params, timeoutSeconds, connection);
    }
    return await serveStatic(handlerPath, request);
  } catch (error) {
    return jsonResponse(500, { error: "handler_stat_failed", message: error instanceof Error ? error.message : String(error) }, request.method);
  }
}

function parseListenAddr(addr: string): { hostname: string; port: number } {
  if (addr.startsWith(":")) {
    return { hostname: "0.0.0.0", port: Number.parseInt(addr.slice(1), 10) };
  }
  if (addr.startsWith("[") && addr.includes("]")) {
    const { host, port } = splitHostPort(addr);
    return { hostname: host, port: Number.parseInt(port, 10) };
  }
  if ([...addr].filter((ch) => ch === ":").length === 1) {
    const idx = addr.lastIndexOf(":");
    return { hostname: addr.slice(0, idx), port: Number.parseInt(addr.slice(idx + 1), 10) };
  }
  return { hostname: addr, port: 8080 };
}

function logResult(request: Request, status: number, start: number): void {
  const url = new URL(request.url);
  const elapsed = (performance.now() - start) / 1000;
  console.error(`${request.method} ${url.pathname} → ${status} (${elapsed.toFixed(6)}s)`);
}

async function serveFilesystem(
  routeDir: string,
  segs: string[],
  requestPath: string,
  request: Request,
  timeoutSeconds: number,
  connection: Connection,
): Promise<Response> {
  if (segs.some((seg) => seg.includes("/"))) {
    return jsonResponse(404, { error: "not_found", path: requestPath }, request.method);
  }
  const fullPath = segs.length === 0 ? routeDir : [routeDir, ...segs].join("/");
  let info: Deno.FileInfo;
  try {
    info = await Deno.stat(fullPath);
  } catch {
    return jsonResponse(404, { error: "not_found", path: requestPath }, request.method);
  }
  if (!info.isDirectory) {
    return serveFallbackFile(fullPath, info, request, timeoutSeconds, connection);
  }
  const preferred = await findDirectoryIndex(fullPath);
  if (preferred) {
    return serveFallbackFile(preferred.path, null, request, timeoutSeconds, connection);
  }
  return serveDirListing(fullPath, requestPath, request.method);
}

async function serveFallbackFile(
  path: string,
  info: Deno.FileInfo | null,
  request: Request,
  timeoutSeconds: number,
  connection: Connection,
): Promise<Response> {
  const fileInfo = info ?? await Deno.stat(path);
  if (fileInfo.mode != null && (fileInfo.mode & 0o111) !== 0) {
    return executeHandler(path, request, {}, timeoutSeconds, connection);
  }
  return serveStatic(path, request);
}

async function findDirectoryIndex(dirPath: string): Promise<{ kind: "static" | "exec"; path: string } | null> {
  for (const name of ["index.html", "index.htm"]) {
    const candidate = joinFsPath(dirPath, name);
    try {
      const info = await Deno.stat(candidate);
      if (info.isFile) {
        return { kind: "static", path: candidate };
      }
    } catch {
    }
  }

  const executableIndexes: string[] = [];
  try {
    for await (const entry of Deno.readDir(dirPath)) {
      if (!entry.isFile || !entry.name.startsWith("index.")) {
        continue;
      }
      const candidate = joinFsPath(dirPath, entry.name);
      if (await isExecutable(candidate)) {
        executableIndexes.push(candidate);
      }
    }
  } catch {
    return null;
  }
  executableIndexes.sort((a, b) => a.localeCompare(b));
  return executableIndexes.length > 0 ? { kind: "exec", path: executableIndexes[0] } : null;
}

const SINGLE_USER = "fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.";

async function serveDirListing(dirPath: string, requestPath: string, method: string): Promise<Response> {
  const entries: Array<{ name: string; isDir: boolean }> = [];
  try {
    for await (const entry of Deno.readDir(dirPath)) {
      entries.push({ name: entry.name, isDir: entry.isDirectory });
    }
  } catch (error) {
    return jsonResponse(500, { error: "dir_listing_failed", message: error instanceof Error ? error.message : String(error) }, method);
  }
  entries.sort((a, b) => a.name.localeCompare(b.name));
  const title = `Index of ${requestPath}`;
  let html = `<!DOCTYPE html><html><head><title>${title}</title></head><body><h1>${title}</h1><ul>`;
  if (requestPath !== "/") {
    html += `<li><a href="../">../</a></li>`;
  }
  for (const entry of entries) {
    if (entry.isDir) {
      html += `<li><a href="${entry.name}/">${entry.name}/</a></li>`;
    } else {
      html += `<li><a href="${entry.name}">${entry.name}</a></li>`;
    }
  }
  html += `</ul><footer><p>${SINGLE_USER}</p></footer></body></html>`;
  const body = textEncoder.encode(html);
  const headers = new Headers();
  headers.set("content-type", "text/html; charset=utf-8");
  headers.set("content-length", String(body.length));
  return new Response(method === "HEAD" ? null : responseBody(body), { status: 200, headers });
}

async function handleRequest(app: App, request: Request, connection: Connection): Promise<Response> {
  const { root, routeDir, timeoutSeconds } = app;
  const start = performance.now();
  const url = new URL(request.url);
  let response: Response;

  try {
    const segs = normalizeRequestPath(url.pathname);
    if (segs.length === 1 && segs[0] === DEFINITION && definitionAt(routeDir)) {
      const wantsEvents = request.method === "GET" && /text\/event-stream/i.test(request.headers.get("accept") ?? "");
      if (request.method === "POST" || request.method === "DELETE" || wantsEvents) {
        response = request.method === "POST"
          ? await answerMcp(app, request, connection)
          : jsonResponse(405, { error: "method_not_allowed", allow: ["GET", "POST"] }, request.method, { allow: "GET, POST" });
        logResult(request, response.status, start);
        return response;
      }
    }

    const match = root.match(segs);
    if (!match.node || (match.node.handlers.size === 0 && match.node.implicitHandler === null)) {
      response = await serveFilesystem(routeDir, segs, url.pathname, request, timeoutSeconds, connection);
      logResult(request, response.status, start);
      return response;
    }

    const handlerPath = match.node.handlerFor(request.method);
    if (!handlerPath) {
      if (match.node.handlers.size > 0) {
        const allowed = [...match.node.handlers.keys()].sort();
        response = jsonResponse(405, { error: "method_not_allowed", allow: allowed }, request.method, {
          allow: allowed.join(", "),
        });
        logResult(request, response.status, start);
        return response;
      } else {
        response = await serveFilesystem(routeDir, segs, url.pathname, request, timeoutSeconds, connection);
        logResult(request, response.status, start);
        return response;
      }
    }

    response = await runHandler(handlerPath, request, match.params ?? {}, timeoutSeconds, connection);
  } catch {
    response = jsonResponse(400, { error: "invalid_path", path: url.pathname }, request.method);
  }

  logResult(request, response.status, start);
  return response;
}

/* MCP definition files (MCP §2, §3, §5) */

const DEFINITION = "mcp.json";
const TOOL_NAME = /^[\w-]{1,64}$/;
const HEADER_NAME = /^[\w!#$%&'*+.^`|~-]+$/;
const HEADER_VALUE = /^[^\0\r\n]*$/;
const CONTENT_HEADER = /^content-(type|length)$/i;
const BODY_METHODS = ["POST", "PUT", "PATCH"];
const CALL_METHODS = ["GET", ...BODY_METHODS, "DELETE"];

// deno-lint-ignore no-explicit-any
type Json = any;
type JsonObject = Record<string, Json>;

/** What requests need to know, however they arrive. */
type App = {
  root: Node;
  routes: RouteItem[];
  routeDir: string;
  timeoutSeconds: number;
  mcpProblems: Set<string>;
};

type Tool = {
  route: string;
  path: string;
  method?: string; // none when the call decides
  contentType?: string;
  label: string;
  definition: JsonObject;
};

type Loaded = {
  root: JsonObject | null;
  rootProblem?: string;
  tools: Tool[];
  invalid: string[];
  leftOut: string[];
};

const messageOf = (error: unknown): string => error instanceof Error ? error.message : String(error);
const nameOf = (path: string): string => path.slice(path.lastIndexOf("/") + 1);
const directoryOf = (path: string): string => path.slice(0, path.lastIndexOf("/"));

const isObject = (value: Json): value is JsonObject => typeof value === "object" && value !== null && !Array.isArray(value);
const isText = (value: Json): value is string => typeof value === "string";
const isSchema = (value: Json): boolean => isObject(value) || typeof value === "boolean";
const isObjectSchema = (value: Json): boolean =>
  isObject(value) &&
  value.type === "object" &&
  (value.properties === undefined || (isObject(value.properties) && Object.values(value.properties).every(isSchema))) &&
  (value.required === undefined || (Array.isArray(value.required) && value.required.every(isText)));

/** Each field: what it must be, and the check for it. */
type Fields = Record<string, [string, (value: Json) => boolean]>;

const ROOT_FIELDS: Fields = {
  default: ['"include" or "exclude"', (value) => value === "include" || value === "exclude"],
  name: ["text", isText],
  instructions: ["text", isText],
};
const FILE_FIELDS: Fields = { tools: ["an object", isObject] };
const ENTRY_FIELDS: Fields = {
  name: ["1 to 64 of A-Z a-z 0-9 _ -", (value) => isText(value) && TOOL_NAME.test(value)],
  title: ["text", isText],
  description: ["text", isText],
  path: ['a JSON Schema with "type": "object"', isObjectSchema],
  query: ['a JSON Schema with "type": "object", or false', (value) => value === false || isObjectSchema(value)],
  headers: ['a JSON Schema with "type": "object"', isObjectSchema],
  body: ["a JSON Schema, true or false", isSchema],
  contentType: ["a content type", (value) => isText(value) && HEADER_VALUE.test(value)],
  method: ["an HTTP method", (value) => HTTP_METHODS.has(value)],
  annotations: ["an object", isObject],
};

function checkFields(value: JsonObject, fields: Fields, where: string): void {
  for (const [name, content] of Object.entries(value)) {
    if (!Object.hasOwn(fields, name)) {
      throw new Error(`${where}unknown field "${name}"`);
    }
    const [expected, fits] = fields[name];
    if (!fits(content)) {
      throw new Error(`${where}"${name}" must be ${expected}`);
    }
  }
}

function paramsOf(route: string): string[] {
  return route.split("/").filter((segment) => segment.startsWith(":")).map((segment) => segment.slice(1));
}

/** The definition file directly in `directory`, or null. An executable one is a handler (MCP §2.1). */
function definitionAt(directory: string): string | null {
  const path = joinFsPath(directory, DEFINITION);
  try {
    const info = Deno.statSync(path);
    return info.isFile && !hasExecuteBit(info) ? path : null;
  } catch {
    return null;
  }
}

/** What the file says, or an error that says why it is invalid (MCP §5.1). */
function readDefinition(app: App, path: string): JsonObject {
  const directory = directoryOf(path);
  const atRoot = directory === app.routeDir;
  const content = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Deno.readFileSync(path)));
  if (!isObject(content)) {
    throw new Error("it must hold one JSON object");
  }
  checkFields(content, atRoot ? { ...ROOT_FIELDS, ...FILE_FIELDS } : FILE_FIELDS, "");
  if (atRoot && content.default === undefined) {
    throw new Error(`"default" must be ${ROOT_FIELDS.default[0]}`);
  }
  const names = [...Deno.readDirSync(directory)].map((entry) => entry.name);
  for (const [key, entry] of Object.entries(content.tools ?? {}) as [string, Json][]) {
    const where = `tools: "${key}": `;
    const handler = joinFsPath(directory, key);
    if (!names.includes(key)) {
      throw new Error(`${where}there is no such file here`);
    }
    const isMethodFile = HTTP_METHODS.has(key.toUpperCase());
    const info = Deno.statSync(handler);
    if (!info.isFile || !(isMethodFile || hasExecuteBit(info))) {
      throw new Error(`${where}this is not a handler`);
    }
    if (typeof entry === "boolean") {
      continue;
    }
    if (!isObject(entry)) {
      throw new Error(`${where}must be true, false or an object`);
    }
    checkFields(entry, ENTRY_FIELDS, where);
    if (entry.method && isMethodFile) {
      throw new Error(`${where}"method" is only for a handler of all methods`);
    }
    // A handler added since startup has no route yet.
    const route = app.routes.find((each) => each.path === handler)?.route ?? handler.slice(app.routeDir.length);
    const extra = Object.keys(entry.path?.properties ?? {}).find((name) => !paramsOf(route).includes(name));
    if (extra !== undefined) {
      throw new Error(`${where}"path" has "${extra}", which is no parameter of ${route}`);
    }
    const refused = Object.keys(entry.headers?.properties ?? {}).find((name) => CONTENT_HEADER.test(name));
    if (refused) {
      throw new Error(`${where}"headers" cannot have ${refused}`);
    }
  }
  return content;
}

/** MCP §3. */
function toolName(method: string, route: string): string {
  const segments = route.split("/").filter(Boolean).map((segment) => segment.replace(/^:/, "by_"));
  return [...(method === "*" ? [] : [method.toLowerCase()]), ...segments].join("_").replace(/[^\w-]/gu, "_");
}

/** The tool for a route; `entry` has what its definition file says about it (MCP §3, §4.1). */
function toolOf({ method, route, path }: RouteItem, entry: JsonObject): Tool {
  const fixed: string | undefined = method === "*" ? entry.method : method;
  const params = paramsOf(route);
  const query = entry.query ?? { type: "object" };
  const body = entry.body ?? (!fixed || BODY_METHODS.includes(fixed));
  const properties: JsonObject = {};
  const required: string[] = [];
  const offer = (name: string, schema: Json, needed: boolean) => {
    properties[name] = schema;
    if (needed) {
      required.push(name);
    }
  };
  if (params.length > 0) {
    const derived = Object.fromEntries(params.map((name) => [name, { type: "string" }]));
    const all = { ...derived, ...entry.path?.properties };
    offer("path", { type: "object", ...entry.path, properties: all, required: [...new Set(params)], additionalProperties: false }, true);
  }
  if (query) {
    offer("query", query, query.required?.length > 0);
  }
  if (entry.headers) {
    offer("headers", entry.headers, entry.headers.required?.length > 0);
  }
  if (body === true) {
    offer("body", { description: "The request body. Text is sent as it is, and any other value as JSON." }, false);
  } else if (body) {
    offer("body", body, true);
  }
  if (!fixed) {
    offer("method", { type: "string", enum: CALL_METHODS, description: "Default: POST with a body, and GET without." }, false);
  }
  return {
    route,
    path,
    method: fixed,
    contentType: entry.contentType,
    label: `${method} ${route}`,
    definition: {
      name: entry.name ?? toolName(method, route),
      ...(entry.title === undefined ? {} : { title: entry.title }),
      description: entry.description ?? (method === "*" ? route : `${method} ${route}`),
      inputSchema: { type: "object", properties, ...(required.length > 0 ? { required } : {}), additionalProperties: false },
      ...(entry.annotations ? { annotations: entry.annotations } : {}),
    },
  };
}

/**
 * The tools as the definition files describe them now (MCP §5.3), or `root: null` when MCP is off.
 * `invalid` has a line for each invalid file, `rootProblem` the one for the root file.
 */
function loadTools(app: App): Loaded {
  const invalid: string[] = [];
  const files = new Map<string, { content: JsonObject | null; problem?: string }>();
  const load = (directory: string) => {
    let found = files.get(directory);
    if (!found) {
      found = { content: null };
      const path = definitionAt(directory);
      try {
        found.content = path === null ? null : readDefinition(app, path);
      } catch (error) {
        found.problem = `${path}: ${messageOf(error)}`;
        invalid.push(found.problem);
      }
      files.set(directory, found);
    }
    return found;
  };
  const { content: root, problem: rootProblem } = load(app.routeDir);
  const loaded: Loaded = { root, rootProblem, tools: [], invalid, leftOut: [] };
  if (!root && !rootProblem) {
    return loaded;
  }
  for (const route of app.routes) {
    const { content, problem } = load(directoryOf(route.path));
    if (problem || !root) {
      continue;
    }
    const key = nameOf(route.path);
    const written = content?.tools && Object.hasOwn(content.tools, key) ? content.tools[key] : undefined;
    const entry = written ?? (root.default === "include" && route.method !== "HEAD" && route.method !== "OPTIONS");
    if (entry) {
      loaded.tools.push(toolOf(route, entry === true ? {} : entry));
    }
  }
  const named = Map.groupBy(loaded.tools, (tool) => tool.definition.name as string);
  for (const [name, same] of named) {
    const why = !TOOL_NAME.test(name) ? "is too long" : same.length > 1 ? "is not unique" : null;
    if (why) {
      loaded.leftOut.push(`tool name ${name} ${why}, so MCP leaves out: ${same.map((tool) => tool.label).join(", ")}`);
      loaded.tools = loaded.tools.filter((tool) => tool.definition.name !== name);
    }
  }
  return loaded;
}

/** `loadTools`, with each problem logged when it appears. */
function currentTools(app: App): Loaded {
  const loaded = loadTools(app);
  const problems = [...loaded.invalid, ...loaded.leftOut];
  for (const problem of problems) {
    if (!app.mcpProblems.has(problem)) {
      console.error(`mcp: ${problem}`);
    }
  }
  app.mcpProblems = new Set(problems);
  return loaded;
}

/* MCP calls (MCP §4) */

class ArgumentError extends Error {}

const isScalar = (value: Json): value is string | number | boolean => ["string", "number", "boolean"].includes(typeof value);

/** The equivalent request (MCP §4.2), or an ArgumentError (MCP §4.3). */
function requestOf(tool: Tool, given: JsonObject): HandlerRequest {
  const wrong = (message: string): never => {
    throw new ArgumentError(message);
  };
  const offered = tool.definition.inputSchema;
  const groups = Object.keys(offered.properties);
  for (const name of Object.keys(given)) {
    if (!groups.includes(name)) {
      wrong(`unknown argument ${name}; expected ${groups.join(", ") || "none"}`);
    }
  }
  const group = (name: string): JsonObject => {
    if (!Object.hasOwn(given, name)) {
      return {};
    }
    return isObject(given[name]) ? given[name] : wrong(`${name} must be an object`);
  };
  const encode = (value: string | number | boolean, where: string): string => {
    try {
      return encodeURIComponent(value);
    } catch {
      return wrong(`${where} is not valid Unicode`);
    }
  };
  const isSegment = (value: string): boolean => {
    try {
      return value !== "." && normalizeRequestPath(value).length === 1;
    } catch {
      return false;
    }
  };

  const values = group("path");
  const params = paramsOf(tool.route);
  for (const name of Object.keys(values)) {
    if (!params.includes(name)) {
      wrong(`unknown parameter path.${name}`);
    }
  }
  const segments = tool.route.split("/").filter(Boolean).map((segment) => {
    if (!segment.startsWith(":")) {
      return encode(segment, tool.route);
    }
    const name = segment.slice(1);
    const where = `path.${name}`;
    if (!Object.hasOwn(values, name)) {
      wrong(`${where} is required`);
    }
    if (!isScalar(values[name])) {
      wrong(`${where} must be text, a number or a boolean`);
    }
    const value = encode(values[name], where);
    return isSegment(value) ? value : wrong(`${where} is not a usable path segment`);
  });
  for (const name of offered.required ?? []) {
    if (!Object.hasOwn(given, name)) {
      wrong(`${name} is required`);
    }
  }

  const query = Object.entries(group("query")).flatMap(([name, value]) => {
    const items: Json[] = Array.isArray(value) ? value : [value];
    if (!items.every(isScalar)) {
      wrong(`query.${name} must be text, a number, a boolean or an array of these`);
    }
    return items.map((item) => `${encode(name, "query")}=${encode(item, `query.${name}`)}`);
  });

  const headers = new Map<string, string>();
  for (const [name, value] of Object.entries(group("headers"))) {
    if (!HEADER_NAME.test(name) || CONTENT_HEADER.test(name)) {
      wrong(`headers.${name} is not allowed`);
    }
    if (!isScalar(value) || !HEADER_VALUE.test(String(value))) {
      wrong(`headers.${name} must be one line of text, a number or a boolean`);
    }
    headers.set(name.toLowerCase(), String(value));
  }

  const { method } = given;
  if (method !== undefined && !CALL_METHODS.includes(method)) {
    wrong(`method must be one of ${CALL_METHODS.join(", ")}`);
  }
  let body: Uint8Array<ArrayBuffer> | null = null;
  if (Object.hasOwn(given, "body")) {
    const text = isText(given.body);
    body = textEncoder.encode(text ? given.body : JSON.stringify(given.body));
    headers.set("content-type", tool.contentType ?? (text ? "text/plain; charset=utf-8" : "application/json"));
    headers.set("content-length", String(body.length));
  }
  return {
    method: tool.method ?? method ?? (body ? "POST" : "GET"),
    url: `http://localhost/${segments.join("/")}${query.length > 0 ? `?${query.join("&")}` : ""}`,
    headers,
    arrayBuffer: () => Promise.resolve(body?.buffer ?? new ArrayBuffer(0)),
  };
}

const textContent = (text: string): JsonObject => ({ type: "text", text });

/** MCP §4.4. */
function contentOf(bytes: Uint8Array, contentType: string, path: string): JsonObject {
  try {
    return textContent(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes));
  } catch {
    const type = contentType.split(";")[0].trim();
    const data = btoa(Array.from(bytes, (byte) => String.fromCharCode(byte)).join(""));
    const kind = type.split("/")[0];
    if (kind === "image" || kind === "audio") {
      return { type: kind, data, mimeType: type };
    }
    // Handler output is labelled JSON whatever it is, and JSON would have been text.
    const mimeType = type === "application/json" ? "application/octet-stream" : type;
    return { type: "resource", resource: { uri: `fsrouter:${path}`, mimeType, blob: data } };
  }
}

/** Run the tool's handler as its equivalent request would. */
async function callTool(app: App, tool: Tool, given: JsonObject, connection: Connection, cancelled: AbortSignal): Promise<JsonObject> {
  let request: HandlerRequest;
  try {
    request = requestOf(tool, given);
  } catch (error) {
    if (!(error instanceof ArgumentError)) {
      throw error;
    }
    return { content: [textContent(JSON.stringify({ error: "invalid_arguments", message: error.message }))], isError: true };
  }
  const start = performance.now();
  const url = new URL(request.url);
  const { node, params } = app.root.match(normalizeRequestPath(url.pathname));
  // A literal segment can win over the tool's parameter; then this is another handler's URL.
  const response = node?.handlerFor(request.method) === tool.path
    ? await runHandler(tool.path, { ...request, cancelled }, params ?? {}, app.timeoutSeconds, connection)
    : jsonResponse(404, { error: "not_found", path: url.pathname }, request.method);
  const { status, headers } = response;
  const content = contentOf(new Uint8Array(await response.arrayBuffer()), headers.get("content-type") ?? "", url.pathname);
  const elapsed = (performance.now() - start) / 1000;
  console.error(`mcp: ${request.method} ${url.pathname}${url.search} → ${status} (${elapsed.toFixed(6)}s)`);
  return { content: [content], isError: status >= 400, _meta: { "fsrouter/status": status } };
}

/* MCP messages (MCP §6) */

const MCP_VERSION = "1.0.0";
const REVISION = "2026-07-28";
const EARLIER = ["2025-11-25", "2025-06-18"];
const REVISIONS = [REVISION, ...EARLIER];
const META = "io.modelcontextprotocol/";

/** An error to answer with: `code` is JSON-RPC's, `status` HTTP's. */
class RpcError extends Error {
  constructor(readonly code: number, message: string, readonly status = 200, readonly data?: Json) {
    super(message);
  }
}

type RpcMessage = { id?: string | number; method: string; params?: JsonObject };

const reply = (id: Json, result: JsonObject): JsonObject => ({ jsonrpc: "2.0", id, result });
const errorReply = (id: Json, { code, message, data }: RpcError): JsonObject => ({
  jsonrpc: "2.0",
  ...(id === undefined ? {} : { id }),
  error: { code, message, ...(data === undefined ? {} : { data }) },
});

function parseMessage(text: string): RpcMessage {
  let message: Json;
  try {
    message = JSON.parse(text);
  } catch {
    throw new RpcError(-32700, "Parse error", 400);
  }
  const { jsonrpc, id, method, params } = isObject(message) ? message : {} as JsonObject;
  const idFits = id === undefined || isText(id) || Number.isInteger(id);
  if (jsonrpc !== "2.0" || !isText(method) || !idFits || !(params === undefined || isObject(params))) {
    throw new RpcError(-32600, "Invalid request: expected one JSON-RPC request or notification", 400);
  }
  return { id, method, params };
}

const requestedRevision = ({ params }: RpcMessage): Json => params?._meta?.[`${META}protocolVersion`];
const unsupported = (requested: Json): RpcError =>
  new RpcError(-32022, "Unsupported protocol version", 400, { supported: REVISIONS, requested });

/** The metadata that revision 2026-07-28 wants in each request. */
function checkMeta(message: RpcMessage): void {
  const version = requestedRevision(message);
  if (version === undefined) {
    throw new RpcError(-32602, `Missing _meta ${META}protocolVersion. Supported: ${REVISIONS.join(", ")}`, 400);
  }
  if (!REVISIONS.includes(version)) {
    throw unsupported(version);
  }
  if (!isObject(message.params?._meta[`${META}clientCapabilities`])) {
    throw new RpcError(-32602, `Missing _meta ${META}clientCapabilities`, 400);
  }
}

function unwrap(value: string): string {
  const encoded = value.match(/^=\?base64\?(.*)\?=$/)?.[1];
  try {
    return encoded === undefined ? value : textDecoder.decode(Uint8Array.from(atob(encoded), (each) => each.charCodeAt(0)));
  } catch {
    return value;
  }
}

/** The headers that revision 2026-07-28 wants to match the message. */
function checkHeaders(message: RpcMessage, headers: Headers): void {
  const expected: JsonObject = { "MCP-Protocol-Version": requestedRevision(message), "Mcp-Method": message.method };
  if (message.method === "tools/call") {
    expected["Mcp-Name"] = message.params?.name;
  }
  for (const [name, value] of Object.entries(expected)) {
    const header = headers.get(name);
    if (header === null) {
      throw new RpcError(-32020, `Header mismatch: ${name} is missing`, 400);
    }
    if (value !== undefined && unwrap(header) !== value) {
      throw new RpcError(-32020, `Header mismatch: ${name} '${header}' does not match the body`, 400);
    }
  }
}

/** The result for one request. `earlier` is for a client that opened with `initialize`. */
async function resultOf(app: App, message: RpcMessage, earlier: boolean, connection: Connection, cancelled: AbortSignal): Promise<JsonObject> {
  const { method, params = {} } = message;
  const { root, rootProblem, tools } = currentTools(app);
  const serverInfo = { name: root?.name ?? "fsrouter", version: MCP_VERSION };
  const instructions = [SINGLE_USER, root?.instructions].filter(Boolean).join("\n\n");
  const capabilities = { tools: {} };
  const complete = ({ _meta, ...result }: JsonObject) => ({ resultType: "complete", ...result, _meta: { ..._meta, [`${META}serverInfo`]: serverInfo } });
  const uncached = { ttlMs: 0, cacheScope: "private" };
  if (method === "server/discover") {
    return complete({ supportedVersions: REVISIONS, capabilities, instructions, ...uncached });
  }
  if (earlier && method === "initialize") {
    const protocolVersion = EARLIER.includes(params.protocolVersion) ? params.protocolVersion : EARLIER[0];
    return { protocolVersion, capabilities, serverInfo, instructions };
  }
  if (earlier && method === "ping") {
    return {};
  }
  if (method !== "tools/list" && method !== "tools/call") {
    throw new RpcError(-32601, `Method not found: ${method}`, earlier ? 200 : 404);
  }
  if (!root) {
    throw new RpcError(-32603, rootProblem ?? `there is no ${joinFsPath(app.routeDir, DEFINITION)}`);
  }
  if (method === "tools/list") {
    return complete({ tools: tools.map((tool) => tool.definition), ...uncached });
  }
  const { name, arguments: given = {} } = params;
  if (!isText(name)) {
    throw new RpcError(-32602, "Invalid params: name must be text");
  }
  if (!isObject(given)) {
    throw new RpcError(-32602, "Invalid params: arguments must be an object");
  }
  const tool = tools.find((each) => each.definition.name === name);
  if (!tool) {
    throw new RpcError(-32602, `Unknown tool: ${name}`);
  }
  return complete(await callTool(app, tool, given, connection, cancelled));
}

/** The error to send: any other one is a mistake in here, or a file that went away. */
function asRpcError(error: unknown): RpcError {
  if (error instanceof RpcError) {
    return error;
  }
  console.error(`error: mcp: ${messageOf(error)}`);
  return new RpcError(-32603, "Internal error");
}

/** Whether a page at this `Origin` is on this computer. */
function originAllowed(origin: string | null): boolean {
  if (origin === null) {
    return true;
  }
  const host = URL.canParse(origin) ? new URL(origin).hostname : "";
  return host === "localhost" || host === "[::1]" || /^127\.\d+\.\d+\.\d+$/.test(host);
}

/** One message over HTTP (MCP §7.1). */
async function answerMcp(app: App, request: Request, connection: Connection): Promise<Response> {
  let id: Json;
  try {
    const text = await request.text();
    if (!originAllowed(request.headers.get("origin"))) {
      throw new RpcError(-32600, "Origin is not on this computer", 403);
    }
    const message = parseMessage(text);
    id = message.id;
    if (id === undefined) {
      return new Response(null, { status: 202 });
    }
    const version = request.headers.get("mcp-protocol-version");
    const modern = requestedRevision(message) !== undefined;
    const earlier = !modern && (message.method === "initialize" || EARLIER.includes(version ?? ""));
    if (!earlier) {
      if (!modern && version !== null && !REVISIONS.includes(version)) {
        throw unsupported(version);
      }
      checkHeaders(message, request.headers);
      checkMeta(message);
    }
    // For earlier clients a lost connection does not mean that the call is cancelled.
    const cancelled = earlier ? new AbortController().signal : request.signal;
    return jsonResponse(200, reply(id, await resultOf(app, message, earlier, connection, cancelled)), request.method);
  } catch (caught) {
    const error = asRpcError(caught);
    return jsonResponse(error.status, errorReply(id, error), request.method);
  }
}

/** The lines of stdin until it ends or `stopped` resolves. */
async function* inputLines(stopped: Promise<void>): AsyncGenerator<string> {
  const reader = Deno.stdin.readable.getReader();
  const decoder = new TextDecoder();
  const ended = stopped.then(() => ({ done: true, value: undefined }) as const);
  let parts: string[] = [];
  while (true) {
    const { done, value } = await Promise.race([ended, reader.read()]);
    if (done) {
      break;
    }
    const [first, ...rest] = decoder.decode(value, { stream: true }).split("\n");
    parts.push(first);
    for (const piece of rest) {
      yield parts.join("");
      parts = [piece];
    }
  }
  yield parts.join("");
}

/** Speak MCP on stdin and stdout (MCP §7.2) until the input ends or `stopped` resolves, then shut down (§9). */
async function serveStdio(app: App, stopped: Promise<void>): Promise<void> {
  const output = Deno.stdout.writable.getWriter();
  // The client may leave before it has read everything.
  output.closed.catch(() => {});
  let written: Promise<unknown> = Promise.resolve();
  const write = (message: JsonObject) => {
    written = output.write(textEncoder.encode(`${JSON.stringify(message)}\n`)).catch(() => {});
  };

  const running = new Map<string | number, AbortController>();
  let opened = false;
  const handle = async (line: string) => {
    let id: string | number | undefined;
    const cancel = new AbortController();
    try {
      const message = parseMessage(line);
      id = message.id;
      if (id === undefined) {
        if (message.method === "notifications/cancelled") {
          running.get(message.params?.requestId)?.abort();
        }
        return;
      }
      running.set(id, cancel);
      opened ||= message.method === "initialize";
      const earlier = opened && requestedRevision(message) === undefined;
      if (!earlier) {
        checkMeta(message);
      }
      const result = await resultOf(app, message, earlier, null, cancel.signal);
      if (!cancel.signal.aborted) {
        write(reply(id, result));
      }
    } catch (error) {
      if (!cancel.signal.aborted) {
        write(errorReply(id, asRpcError(error)));
      }
    } finally {
      if (id !== undefined && running.get(id) === cancel) {
        running.delete(id);
      }
    }
  };

  const calls = new Set<Promise<void>>();
  try {
    for await (const line of inputLines(stopped)) {
      if (line.trim()) {
        const call: Promise<void> = handle(line).finally(() => calls.delete(call));
        calls.add(call);
      }
    }
  } catch (error) {
    console.error(`error: mcp: ${messageOf(error)}`);
  }
  console.error("shutting down...");
  const after = (milliseconds: number) => new Promise((done) => setTimeout(done, milliseconds));
  await Promise.race([Promise.all(calls), after(SHUTDOWN_MS)]);
  for (const child of children) {
    killChild(child);
  }
  // Not in the middle of a message, unless the client has stopped reading.
  await Promise.race([written, after(1000)]);
}

async function main(): Promise<void> {
  const routeDir = envOr("ROUTE_DIR", "./routes");
  const listenAddr = envOr("LISTEN_ADDR", "127.0.0.1:8080");
  const timeoutSeconds = parseTimeout(envOr("COMMAND_TIMEOUT", "30"));
  const mcpStdio = envOr("MCP_STDIO", "0");
  if (mcpStdio !== "0" && mcpStdio !== "1") {
    console.error(`invalid MCP_STDIO: ${mcpStdio}`);
    Deno.exit(1);
  }

  let root: Node;
  try {
    root = await buildTree(routeDir);
  } catch (error) {
    console.error(`failed to scan ${routeDir}: ${error instanceof Error ? error.message : String(error)}`);
    Deno.exit(1);
    throw error;
  }

  const routes: RouteItem[] = [];
  await collectRoutes(root, "", routes);
  printRoutes(routes, routeDir);
  // MCP §6 has tools by pattern and then method, whatever the locale.
  const compare = (a: string, b: string) => a < b ? -1 : a > b ? 1 : 0;
  routes.sort((a, b) => compare(a.route, b.route) || compare(a.method, b.method));

  const absRouteDir = await Deno.realPath(routeDir).catch(() => routeDir);
  const app: App = { root, routes, routeDir: absRouteDir, timeoutSeconds, mcpProblems: new Set() };
  const loaded = currentTools(app);
  if (loaded.invalid.length > 0) {
    console.error(`not started: ${loaded.invalid.length} invalid MCP definition file(s), listed above`);
    Deno.exit(1);
  }
  for (const { definition, label } of loaded.tools) {
    console.error(`MCP  ${definition.name}  →  ${label}`);
  }
  if (mcpStdio === "1") {
    if (!loaded.root) {
      console.error(`MCP_STDIO needs ${joinFsPath(absRouteDir, DEFINITION)}`);
      Deno.exit(1);
    }
    const stopped = Promise.withResolvers<void>();
    Deno.addSignalListener("SIGINT", stopped.resolve);
    Deno.addSignalListener("SIGTERM", stopped.resolve);
    console.error(`speaking MCP on stdin and stdout (timeout ${timeoutSeconds}s)`);
    console.error(SINGLE_USER);
    await serveStdio(app, stopped.promise);
    Deno.exit(0);
  }

  const bind = parseListenAddr(listenAddr);
  const controller = new AbortController();

  const shutdown = () => {
    console.error("shutting down...");
    controller.abort();
  };
  Deno.addSignalListener("SIGINT", shutdown);
  Deno.addSignalListener("SIGTERM", shutdown);

  console.error(`listening on ${listenAddr} (timeout ${timeoutSeconds}s)`);
  console.error(SINGLE_USER);
  if (!["127.", "localhost:", "[::1]:"].some((local) => listenAddr.startsWith(local))) {
    console.error(`LISTEN_ADDR=${listenAddr} also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.`);
  }
  const server = Deno.serve({ hostname: bind.hostname, port: bind.port, signal: controller.signal }, (request: Request, info: Deno.ServeHandlerInfo<Deno.NetAddr>) => {
    const remoteAddr = info.remoteAddr?.transport === "tcp" ? info.remoteAddr : null;
    return handleRequest(app, request, { remoteAddr, host: request.headers.get("host") ?? listenAddr });
  });
  await server.finished;
}

if (import.meta.main) {
  await main();
}
