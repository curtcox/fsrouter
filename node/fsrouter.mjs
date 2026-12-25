#!/usr/bin/env node
/**
 * fsrouter for Node 22 or later: a directory tree is the route table. One file, no dependencies.
 * The behavior is defined by spec/PROTOCOL.md; section numbers below refer to it, and those that start
 * with "MCP" to spec/MCP.md.
 *
 * Run it (ROUTE_DIR, LISTEN_ADDR, COMMAND_TIMEOUT, ALLOWED_HOSTS, STREAM_AFTER and MCP_STDIO configure
 * it), or import `serve` or `serveStdio`.
 */
import { spawn } from 'node:child_process';
import {
  closeSync,
  createReadStream,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  realpathSync,
  statSync,
} from 'node:fs';
import { createServer } from 'node:http';
import { basename, dirname, extname, join, relative, resolve, sep } from 'node:path';
import { Readable, Writable } from 'node:stream';
import { pathToFileURL } from 'node:url';

const METHODS = new Set(['GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'PATCH', 'OPTIONS']);
const SHUTDOWN_MS = 5000;
const WINDOWS = process.platform === 'win32';
const TYPES = {
  '.html': 'text/html; charset=utf-8', '.htm': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8', '.mjs': 'text/javascript; charset=utf-8', '.json': 'application/json',
  '.xml': 'application/xml', '.txt': 'text/plain; charset=utf-8', '.md': 'text/plain; charset=utf-8',
  '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif', '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon', '.webp': 'image/webp', '.woff2': 'font/woff2', '.pdf': 'application/pdf',
  '.zip': 'application/zip',
};

const toStderr = (text) => process.stderr.write(`${text}\n`);

/** The first line after `#!`, or null. */
export function shebang(path) {
  const file = openSync(path, 'r');
  try {
    const start = Buffer.alloc(256);
    const text = start.toString('utf8', 0, readSync(file, start, 0, start.length, 0));
    return text.startsWith('#!') ? text.slice(2).split('\n', 1)[0].trim() : null;
  } finally {
    closeSync(file);
  }
}

/**
 * §5.1. Windows has no execute bits, so there a file is executable when it starts with `#!`
 * (proposed for the spec: docs/proposals/node-and-local-apps.md).
 */
export const isExecutable = (path, stat = statSync(path), windows = WINDOWS) =>
  stat.isFile() && (windows ? shebang(path) !== null : (stat.mode & 0o111) !== 0);

/** Windows does not read `#!` lines either: the command that does what the line says. */
export function interpreter(line, path) {
  const words = line.split(/\s+/);
  if (/(^|[\\/])env$/.test(words[0])) {
    words.shift();
    if (words[0] === '-S') words.shift();
  }
  const name = words[0].split(/[\\/]/).at(-1);
  return [name === 'node' ? process.execPath : name, ...words.slice(1), path];
}

/* Routes (§3) */

const newNode = () => ({ literal: new Map(), param: null, name: '', handlers: new Map(), implicit: null });

function nodeAt(root, segments) {
  let node = root;
  for (const segment of segments) {
    if (segment.startsWith(':')) {
      node.param ??= Object.assign(newNode(), { name: segment.slice(1) });
      node = node.param;
    } else {
      if (!node.literal.has(segment)) node.literal.set(segment, newNode());
      node = node.literal.get(segment);
    }
  }
  return node;
}

/** `above` holds the real directories on the way down, so a symlink to one of them ends there. */
function scan(root, directory, segments, above, log) {
  const real = realpathSync(directory);
  if (above.includes(real)) return;
  for (const name of readdirSync(directory).sort()) {
    const path = join(directory, name);
    try {
      const stat = statSync(path);
      const method = name.toUpperCase();
      if (stat.isDirectory()) scan(root, path, [...segments, name], [...above, real], log);
      else if (!stat.isFile()) continue;
      else if (METHODS.has(method)) nodeAt(root, segments).handlers.set(method, path);
      else if (isExecutable(path, stat)) nodeAt(root, [...segments, name]).implicit = path;
    } catch (error) {
      log(`warning: skipped ${path}: ${error.message}`);
    }
  }
}

function* routesOf(node, route = '') {
  for (const [method, path] of node.handlers) yield { method, route: route || '/', path };
  if (node.implicit) yield { method: '*', route: route || '/', path: node.implicit };
  for (const [segment, child] of node.literal) yield* routesOf(child, `${route}/${segment}`);
  if (node.param) yield* routesOf(node.param, `${route}/:${node.param.name}`);
}

/** Every route, by pattern and then method. */
function sortedRoutes(root) {
  const key = ({ route, method }) => `${route} ${method}`;
  return [...routesOf(root)].sort((a, b) => (key(a) < key(b) ? -1 : 1));
}

function logRoutes(root, log) {
  for (const { method, route, path } of sortedRoutes(root))
    log(`${method}  ${route}  →  ${path}  [${isExecutable(path) ? 'exec' : 'static'}]`);
}

/* Matching (§4) */

/**
 * The decoded segments, or null for a path to refuse. A segment can hold an encoded separator
 * (`..%2F..`), so `..` is looked for again inside each one after decoding.
 */
export function segmentsOf(path) {
  try {
    const segments = path.split('/').filter(Boolean).map(decodeURIComponent);
    const refused = segments.some((segment) => segment.includes('\0') || segment.split(/[\\/]/).includes('..'));
    return refused ? null : segments;
  } catch {
    return null;
  }
}

function match(root, segments) {
  const params = {};
  let node = root;
  for (const segment of segments) {
    if (node.literal.has(segment)) node = node.literal.get(segment);
    else if (node.param) {
      node = node.param;
      params[node.name] = segment;
    } else return null;
  }
  return { node, params };
}

/** §4.3, §4.5. */
const handlerOf = (node, method) =>
  node?.handlers.get(method) ?? (method === 'HEAD' ? node?.handlers.get('GET') : undefined) ?? node?.implicit;

/* Answers (§5.2, §7) */

function send(request, response, status, type, body, headers = {}) {
  response.writeHead(status, { 'Content-Type': type, 'Content-Length': Buffer.byteLength(body), ...headers });
  response.end(request.method === 'HEAD' ? undefined : body);
}
const fail = (request, response, status, payload, headers) =>
  send(request, response, status, 'application/json', JSON.stringify(payload), headers);

/** One `bytes=` range as [first, last], null for none, or 'unsatisfiable'. */
export function rangeOf(header, size) {
  const [, first, last] = header?.match(/^bytes=(\d*)-(\d*)$/) ?? [];
  if (!first && !last) return null;
  const range = first
    ? [Number(first), Math.min(last ? Number(last) : size - 1, size - 1)]
    : [Math.max(size - Number(last), 0), size - 1];
  return range[0] > range[1] ? 'unsatisfiable' : range;
}

function serveFile(request, response, path, stat) {
  const modified = Math.floor(stat.mtimeMs / 1000) * 1000;
  const headers = {
    'Content-Type': TYPES[extname(path).toLowerCase()] ?? 'application/octet-stream',
    'Last-Modified': new Date(modified).toUTCString(),
    'Accept-Ranges': 'bytes',
  };
  if (Date.parse(request.headers['if-modified-since'] ?? '') >= modified) return response.writeHead(304, headers).end();
  const range = request.headers['if-range'] ? null : rangeOf(request.headers.range, stat.size);
  if (range === 'unsatisfiable')
    return response.writeHead(416, { 'Content-Range': `bytes */${stat.size}` }).end();
  const [start, end] = range ?? [0, stat.size - 1];
  headers['Content-Length'] = end - start + 1;
  if (range) headers['Content-Range'] = `bytes ${start}-${end}/${stat.size}`;
  response.writeHead(range ? 206 : 200, headers);
  if (request.method === 'HEAD' || stat.size === 0) return response.end();
  createReadStream(path, { start, end }).on('error', () => response.destroy()).pipe(response);
}

/* Handlers (§5.3) */

const variable = (name) => name.toUpperCase().replaceAll('-', '_');

function environment(server, request, url, params) {
  const { host, port } = server;
  // Over stdio (MCP §4.2) there is no connection to describe.
  const { socket } = request;
  const query = {};
  for (const [name, value] of url.searchParams) query[`QUERY_${variable(name)}`] ??= value;
  const headers = Object.entries(request.headersDistinct)
    .filter(([name]) => name !== 'content-type' && name !== 'content-length')
    .map(([name, [value]]) => [`HTTP_${variable(name)}`, value]);
  return {
    ...process.env,
    REQUEST_METHOD: request.method,
    REQUEST_URI: request.url,
    REQUEST_PATH: url.pathname,
    QUERY_STRING: url.search.slice(1),
    CONTENT_TYPE: request.headers['content-type'] ?? '',
    CONTENT_LENGTH: request.headers['content-length'] ?? '',
    REMOTE_ADDR: socket ? `${socket.remoteAddress}:${socket.remotePort}` : '',
    SERVER_NAME: socket ? host || 'localhost' : '',
    SERVER_PORT: socket ? String(port()) : '',
    ...Object.fromEntries(Object.entries(params).map(([name, value]) => [`PARAM_${variable(name)}`, value])),
    ...query,
    ...Object.fromEntries(headers),
  };
}

/**
 * §10.3. Collects a handler's output, or passes it on once it has written for `streamAfter` seconds.
 * A slow reader slows the handler; one that leaves does not stop it.
 */
function collect(server, response, stdout) {
  const chunks = [];
  let due = false;
  const out = { streaming: false, chunks };
  const flush = () => {
    if (!due || !chunks.length) return;
    if (!out.streaming) {
      out.streaming = true;
      if (!response.destroyed) response.writeHead(200, { 'Content-Type': 'application/json' });
      response.on('drain', () => stdout.resume()).on('close', () => stdout.resume());
    }
    const data = Buffer.concat(chunks.splice(0));
    if (!response.destroyed && !response.write(data)) stdout.pause();
  };
  const begin = () => {
    due = true;
    flush();
  };
  const timer = server.streamAfter === null ? null : setTimeout(begin, server.streamAfter * 1000);
  stdout.on('data', (chunk) => {
    chunks.push(chunk);
    flush();
  });
  return Object.assign(out, { stop: () => clearTimeout(timer) });
}

function execute(server, request, response, url, path, params) {
  return new Promise((done) => {
    const started = performance.now();
    const failed = (error) => {
      server.log(`exec failed: ${path}: ${error.message}`);
      fail(request, response, 502, { error: 'exec_failed', message: error.message });
      done();
    };
    let child;
    try {
      const [command, ...args] = WINDOWS ? interpreter(shebang(path), path) : [path];
      // A null byte in a value (from a header or the query) makes spawn throw.
      child = spawn(command, args, {
        cwd: dirname(path),
        env: environment(server, request, url, params),
        windowsHide: true,
      });
    } catch (error) {
      return failed(error);
    }
    server.children.add(child);
    const out = collect(server, response, child.stdout);
    const errors = [];
    child.stderr.on('data', (chunk) => errors.push(chunk));
    // A handler may exit without reading its input.
    child.stdin.on('error', () => {});
    request.pipe(child.stdin);
    let late = false;
    const kill = () => {
      child.kill('SIGKILL');
      // Do not wait for the pipes: a grandchild may still hold them.
      for (const stream of child.stdio) stream.destroy();
    };
    const timer = setTimeout(() => {
      late = true;
      kill();
    }, server.timeoutSeconds * 1000);
    // Only MCP calls can be cancelled.
    request.cancelled?.addEventListener('abort', kill);
    child.on('error', (error) => {
      clearTimeout(timer);
      out.stop();
      server.children.delete(child);
      failed(error);
    });
    child.on('close', (code) => {
      clearTimeout(timer);
      out.stop();
      server.children.delete(child);
      if (child.pid === undefined) return;
      const [stdout, stderr] = [Buffer.concat(out.chunks), Buffer.concat(errors)];
      if (stderr.length) server.log(`[${path}] ${stderr.toString().trimEnd()}`);
      if (late) server.log(`timeout: ${path} after ${((performance.now() - started) / 1000).toFixed(1)}s`);
      if (out.streaming) {
        // Status 200 has gone out: only a connection that ends early can still say that it failed.
        if (late || code !== 0) response.destroy();
        else response.end();
      } else if (late) {
        fail(request, response, 504, { error: 'handler_timeout', timeout_seconds: server.timeoutSeconds });
      } else {
        const status = code === 0 ? 200 : code === 1 ? 400 : 500;
        send(request, response, status, 'application/json', code !== 0 && !stdout.length ? stderr : stdout);
      }
      done();
    });
  });
}

const run = (server, request, response, url, path, params = {}) => {
  const stat = statSync(path);
  return isExecutable(path, stat)
    ? execute(server, request, response, url, path, params)
    : serveFile(request, response, path, stat);
};

/* Files that are not handlers (§4.4) */

const escape = (text) =>
  text.replace(/[&<>"']/g, (character) => `&#${character.codePointAt(0)};`);

const SINGLE_USER =
  'fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.';

function listing(directory, path) {
  const names = readdirSync(directory, { withFileTypes: true }).map((entry) => entry.name + (entry.isDirectory() ? '/' : ''));
  const base = path.endsWith('/') ? path : `${path}/`;
  const items = [...(base === '/' ? [] : ['../']), ...names.sort()].map((name) => {
    const href = base + name.split('/').map(encodeURIComponent).join('/');
    return `<li><a href="${escape(href)}">${escape(name)}</a></li>`;
  });
  const title = `Index of ${escape(path)}`;
  return `<!DOCTYPE html><html><head><meta charset="utf-8"><title>${title}</title></head><body><h1>${title}</h1><ul>${items.join('')}</ul><footer><p>${SINGLE_USER}</p></footer></body></html>`;
}

function indexOf(directory) {
  const files = readdirSync(directory).sort().filter((name) => statSync(join(directory, name), { throwIfNoEntry: false })?.isFile());
  const found =
    ['index.html', 'index.htm'].find((name) => files.includes(name)) ??
    files.find((name) => name.startsWith('index.') && isExecutable(join(directory, name)));
  return found ? join(directory, found) : null;
}

function fallback(server, request, response, url, segments) {
  const missing = () => fail(request, response, 404, { error: 'not_found', path: url.pathname });
  // An encoded separator, or on Windows a drive or stream name, is no file name.
  if (segments.some((segment) => (WINDOWS ? /[\\/:]/ : /\//).test(segment))) return missing();
  const path = join(server.routeDir, ...segments);
  const stat = statSync(path, { throwIfNoEntry: false });
  if (stat?.isFile()) return run(server, request, response, url, path);
  if (!stat?.isDirectory()) return missing();
  const index = indexOf(path);
  if (index) return run(server, request, response, url, index);
  return send(request, response, 200, 'text/html; charset=utf-8', listing(path, url.pathname));
}

/** §10.2: whether the `Host` header names one of `allowed`; an entry without a port allows any. */
export function hostAllowed(allowed, header) {
  if (!allowed) return true;
  const host = (header ?? '').toLowerCase();
  return allowed.some((entry) => host === entry || host.replace(/:\d+$/, '') === entry);
}

function urlOf(uri) {
  const [pathname] = uri.split('?', 1);
  const search = uri.slice(pathname.length);
  return { pathname, search, searchParams: new URLSearchParams(search) };
}

async function answer(server, request, response) {
  if (!hostAllowed(server.allowedHosts, request.headers.host))
    return fail(request, response, 421, { error: 'misdirected_request' });
  // Not `new URL(request.url)` alone: it would resolve `..` before it can be refused.
  const [path] = request.url.split('?', 1);
  const segments = path.startsWith('/') ? segmentsOf(path) : null;
  if (!segments) return fail(request, response, 400, { error: 'invalid_path', path });
  if (segments.length === 1 && segments[0] === DEFINITION && definitionAt(server.routeDir)) {
    if (request.method === 'POST') return answerMcp(server, request, response);
    if (request.method === 'DELETE' || (request.method === 'GET' && /text\/event-stream/i.test(request.headers.accept)))
      return fail(request, response, 405, { error: 'method_not_allowed', allow: ['GET', 'POST'] }, { Allow: 'GET, POST' });
  }
  const url = urlOf(request.url);
  const { node, params } = match(server.root, segments) ?? {};
  const handler = handlerOf(node, request.method);
  if (handler) return run(server, request, response, url, handler, params);
  if (!node?.handlers.size) return fallback(server, request, response, url, segments);
  const allow = [...node.handlers.keys()].sort();
  return fail(request, response, 405, { error: 'method_not_allowed', allow }, { Allow: allow.join(', ') });
}

/* MCP definition files (MCP §2, §3, §5) */

const DEFINITION = 'mcp.json';
const TOOL_NAME = /^[\w-]{1,64}$/;
const HEADER_NAME = /^[\w!#$%&'*+.^`|~-]+$/;
const HEADER_VALUE = /^[^\0\r\n]*$/;
const CONTENT_HEADER = /^content-(type|length)$/i;
const BODY_METHODS = ['POST', 'PUT', 'PATCH'];
const CALL_METHODS = ['GET', ...BODY_METHODS, 'DELETE'];

const isObject = (value) => typeof value === 'object' && value !== null && !Array.isArray(value);
const isText = (value) => typeof value === 'string';
const isSchema = (value) => isObject(value) || typeof value === 'boolean';
const isObjectSchema = (value) =>
  isObject(value) &&
  value.type === 'object' &&
  (value.properties === undefined || (isObject(value.properties) && Object.values(value.properties).every(isSchema))) &&
  (value.required === undefined || (Array.isArray(value.required) && value.required.every(isText)));

const ROOT_FIELDS = {
  default: ['"include" or "exclude"', (value) => value === 'include' || value === 'exclude'],
  name: ['text', isText],
  instructions: ['text', isText],
};
const FILE_FIELDS = { tools: ['an object', isObject] };
const ENTRY_FIELDS = {
  name: ['1 to 64 of A-Z a-z 0-9 _ -', (value) => isText(value) && TOOL_NAME.test(value)],
  title: ['text', isText],
  description: ['text', isText],
  path: ['a JSON Schema with "type": "object"', isObjectSchema],
  query: ['a JSON Schema with "type": "object", or false', (value) => value === false || isObjectSchema(value)],
  headers: ['a JSON Schema with "type": "object"', isObjectSchema],
  body: ['a JSON Schema, true or false', isSchema],
  contentType: ['a content type', (value) => isText(value) && HEADER_VALUE.test(value)],
  method: ['an HTTP method', (value) => METHODS.has(value)],
  annotations: ['an object', isObject],
};

function checkFields(value, fields, where) {
  for (const [name, content] of Object.entries(value)) {
    if (!Object.hasOwn(fields, name)) throw new Error(`${where}unknown field "${name}"`);
    const [expected, fits] = fields[name];
    if (!fits(content)) throw new Error(`${where}"${name}" must be ${expected}`);
  }
}

const isMethodFile = (path) => METHODS.has(basename(path).toUpperCase());
const paramsOf = (route) => route.split('/').filter((segment) => segment.startsWith(':')).map((segment) => segment.slice(1));

/** The definition file directly in `directory`, or null. An executable one is a handler (MCP §2.1). */
function definitionAt(directory) {
  const path = join(directory, DEFINITION);
  const stat = statSync(path, { throwIfNoEntry: false });
  return stat?.isFile() && !isExecutable(path, stat) ? path : null;
}

/** What the file says, or an error that says why it is invalid (MCP §5.1). */
function readDefinition(server, path, routes) {
  const directory = dirname(path);
  const atRoot = directory === server.routeDir;
  const content = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(readFileSync(path)));
  if (!isObject(content)) throw new Error('it must hold one JSON object');
  checkFields(content, atRoot ? { ...ROOT_FIELDS, ...FILE_FIELDS } : FILE_FIELDS, '');
  if (atRoot && content.default === undefined) throw new Error(`"default" must be ${ROOT_FIELDS.default[0]}`);
  const names = readdirSync(directory);
  for (const [key, entry] of Object.entries(content.tools ?? {})) {
    const where = `tools: "${key}": `;
    const handler = join(directory, key);
    if (!names.includes(key)) throw new Error(`${where}there is no such file here`);
    if (!statSync(handler).isFile() || !(isMethodFile(handler) || isExecutable(handler)))
      throw new Error(`${where}this is not a handler`);
    if (typeof entry === 'boolean') continue;
    if (!isObject(entry)) throw new Error(`${where}must be true, false or an object`);
    checkFields(entry, ENTRY_FIELDS, where);
    if (entry.method && isMethodFile(handler)) throw new Error(`${where}"method" is only for a handler of all methods`);
    // A handler added since startup has no route yet.
    const route = routes.find((each) => each.path === handler)?.route ?? relative(server.routeDir, handler).replaceAll(sep, '/');
    const extra = Object.keys(entry.path?.properties ?? {}).find((name) => !paramsOf(route).includes(name));
    if (extra !== undefined) throw new Error(`${where}"path" has "${extra}", which is no parameter of ${route}`);
    const refused = Object.keys(entry.headers?.properties ?? {}).find((name) => CONTENT_HEADER.test(name));
    if (refused) throw new Error(`${where}"headers" cannot have ${refused}`);
  }
  return content;
}

/** MCP §3. */
export function toolName(method, route) {
  const segments = route.split('/').filter(Boolean).map((segment) => segment.replace(/^:/, 'by_'));
  return [...(method === '*' ? [] : [method.toLowerCase()]), ...segments].join('_').replace(/[^\w-]/gu, '_');
}

/** The tool for a route; `entry` has what its definition file says about it (MCP §3, §4.1). */
function toolOf({ method, route, path }, entry) {
  const fixed = method === '*' ? entry.method : method;
  const params = paramsOf(route);
  const query = entry.query ?? { type: 'object' };
  const body = entry.body ?? (!fixed || BODY_METHODS.includes(fixed));
  const properties = {};
  const required = [];
  const offer = (name, schema, needed) => {
    properties[name] = schema;
    if (needed) required.push(name);
  };
  if (params.length) {
    const derived = Object.fromEntries(params.map((name) => [name, { type: 'string' }]));
    const all = { ...derived, ...entry.path?.properties };
    offer('path', { type: 'object', ...entry.path, properties: all, required: [...new Set(params)], additionalProperties: false }, true);
  }
  if (query) offer('query', query, query.required?.length > 0);
  if (entry.headers) offer('headers', entry.headers, entry.headers.required?.length > 0);
  if (body === true) offer('body', { description: 'The request body. Text is sent as it is, and any other value as JSON.' }, false);
  else if (body) offer('body', body, true);
  if (!fixed) offer('method', { type: 'string', enum: CALL_METHODS, description: 'Default: POST with a body, and GET without.' }, false);
  return {
    route,
    path,
    method: fixed,
    contentType: entry.contentType,
    label: `${method} ${route}`,
    definition: {
      name: entry.name ?? toolName(method, route),
      ...(entry.title === undefined ? {} : { title: entry.title }),
      description: entry.description ?? (method === '*' ? route : `${method} ${route}`),
      inputSchema: { type: 'object', properties, ...(required.length ? { required } : {}), additionalProperties: false },
      ...(entry.annotations ? { annotations: entry.annotations } : {}),
    },
  };
}

/**
 * The tools as the definition files describe them now (MCP §5.3), or `root: null` when MCP is off.
 * `invalid` has a line for each invalid file, `rootProblem` the one for the root file.
 */
function loadTools(server) {
  const routes = sortedRoutes(server.root);
  const invalid = [];
  const files = new Map();
  const load = (directory) => {
    if (files.has(directory)) return files.get(directory);
    let found;
    try {
      const path = definitionAt(directory);
      found = { content: path && readDefinition(server, path, routes) };
    } catch (error) {
      found = { problem: `${join(directory, DEFINITION)}: ${error.message}` };
      invalid.push(found.problem);
    }
    files.set(directory, found);
    return found;
  };
  const { content: root, problem: rootProblem } = load(server.routeDir);
  if (root === null) return { root, tools: [], invalid, leftOut: [] };
  const tools = [];
  const leftOut = [];
  for (const route of routes) {
    const { content, problem } = load(dirname(route.path));
    if (problem || rootProblem) continue;
    const key = basename(route.path);
    const written = content?.tools && Object.hasOwn(content.tools, key) ? content.tools[key] : undefined;
    const entry = written ?? (root.default === 'include' && route.method !== 'HEAD' && route.method !== 'OPTIONS');
    if (entry) tools.push(toolOf(route, entry === true ? {} : entry));
  }
  const named = Map.groupBy(tools, (tool) => tool.definition.name);
  for (const [name, same] of named) {
    const why = !TOOL_NAME.test(name) ? 'is too long' : same.length > 1 ? 'is not unique' : null;
    if (why) leftOut.push(`tool name ${name} ${why}, so MCP leaves out: ${same.map((tool) => tool.label).join(', ')}`);
    if (why) named.delete(name);
  }
  return { root, rootProblem, tools: tools.filter((tool) => named.has(tool.definition.name)), invalid, leftOut };
}

/** `loadTools`, with each problem logged when it appears. */
function currentTools(server) {
  const loaded = loadTools(server);
  const problems = [...loaded.invalid, ...loaded.leftOut];
  for (const problem of problems) if (!server.mcpProblems.has(problem)) server.log(`mcp: ${problem}`);
  server.mcpProblems = new Set(problems);
  return loaded;
}

/** MCP §5.2. */
function startMcp(server) {
  const { root, tools, invalid } = currentTools(server);
  if (invalid.length) throw new Error(`invalid MCP definition: ${invalid.length === 1 ? invalid[0] : `${invalid.length} files, listed above`}`);
  for (const { definition, label } of tools) server.log(`MCP  ${definition.name}  →  ${label}`);
  return root !== null;
}

/* MCP calls (MCP §4) */

/** Takes what a handler or file answers, in place of an HTTP response. */
class Captured extends Writable {
  statusCode = 200;
  headersSent = false;
  headers = {};
  chunks = [];
  writeHead(status, headers = {}) {
    this.headersSent = true;
    this.statusCode = status;
    this.headers = headers;
    return this;
  }
  _write(chunk, encoding, done) {
    this.chunks.push(chunk);
    done();
  }
}

class ArgumentError extends Error {}

const isScalar = (value) => ['string', 'number', 'boolean'].includes(typeof value);

/** The equivalent request's parts (MCP §4.2), or an ArgumentError (MCP §4.3). */
function requestOf(tool, given) {
  const wrong = (message) => {
    throw new ArgumentError(message);
  };
  const offered = tool.definition.inputSchema;
  const groups = Object.keys(offered.properties);
  for (const name of Object.keys(given))
    if (!groups.includes(name)) wrong(`unknown argument ${name}; expected ${groups.join(', ') || 'none'}`);
  const group = (name) => {
    if (!Object.hasOwn(given, name)) return {};
    return isObject(given[name]) ? given[name] : wrong(`${name} must be an object`);
  };
  const encode = (value, where) => {
    try {
      return encodeURIComponent(value);
    } catch {
      return wrong(`${where} is not valid Unicode`);
    }
  };

  const values = group('path');
  const params = paramsOf(tool.route);
  for (const name of Object.keys(values)) if (!params.includes(name)) wrong(`unknown parameter path.${name}`);
  const segments = tool.route.split('/').filter(Boolean).map((segment) => {
    if (!segment.startsWith(':')) return encode(segment, tool.route);
    const [name, where] = [segment.slice(1), `path.${segment.slice(1)}`];
    if (!Object.hasOwn(values, name)) wrong(`${where} is required`);
    if (!isScalar(values[name])) wrong(`${where} must be text, a number or a boolean`);
    const value = encode(values[name], where);
    if (value === '' || value === '.' || !segmentsOf(value)) wrong(`${where} is not a usable path segment`);
    return value;
  });
  for (const name of offered.required ?? []) if (!Object.hasOwn(given, name)) wrong(`${name} is required`);

  const query = Object.entries(group('query')).flatMap(([name, value]) => {
    const items = Array.isArray(value) ? value : [value];
    if (!items.every(isScalar)) wrong(`query.${name} must be text, a number, a boolean or an array of these`);
    return items.map((item) => `${encode(name, 'query')}=${encode(item, `query.${name}`)}`);
  });

  const headers = {};
  for (const [name, value] of Object.entries(group('headers'))) {
    if (!HEADER_NAME.test(name) || CONTENT_HEADER.test(name)) wrong(`headers.${name} is not allowed`);
    if (!isScalar(value) || !HEADER_VALUE.test(value)) wrong(`headers.${name} must be one line of text, a number or a boolean`);
    headers[name.toLowerCase()] = String(value);
  }

  const { method } = given;
  if (method !== undefined && !CALL_METHODS.includes(method)) wrong(`method must be one of ${CALL_METHODS.join(', ')}`);
  let body = null;
  if (Object.hasOwn(given, 'body')) {
    const text = isText(given.body);
    body = Buffer.from(text ? given.body : JSON.stringify(given.body));
    headers['content-type'] = tool.contentType ?? (text ? 'text/plain; charset=utf-8' : 'application/json');
    headers['content-length'] = String(body.length);
  }
  return {
    method: tool.method ?? method ?? (body ? 'POST' : 'GET'),
    url: `/${segments.join('/')}${query.length ? `?${query.join('&')}` : ''}`,
    headers,
    body,
  };
}

const textContent = (value) => ({ type: 'text', text: value });

/** MCP §4.4. */
function contentOf({ chunks, headers }, path) {
  const bytes = Buffer.concat(chunks);
  try {
    return textContent(new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes));
  } catch {
    const [type] = headers['Content-Type'].split(';');
    const data = bytes.toString('base64');
    const [kind] = type.split('/');
    if (kind === 'image' || kind === 'audio') return { type: kind, data, mimeType: type };
    // Handler output is labelled JSON whatever it is, and JSON would have been text.
    const mimeType = type === 'application/json' ? 'application/octet-stream' : type;
    return { type: 'resource', resource: { uri: `fsrouter:${path}`, mimeType, blob: data } };
  }
}

/** Run the tool's handler as its equivalent request would. `socket` is null over stdio. */
async function callTool(server, tool, given, socket, cancelled) {
  let parts;
  try {
    parts = requestOf(tool, given);
  } catch (error) {
    if (!(error instanceof ArgumentError)) throw error;
    return { content: [textContent(JSON.stringify({ error: 'invalid_arguments', message: error.message }))], isError: true };
  }
  const { body, ...rest } = parts;
  const headersDistinct = Object.fromEntries(Object.entries(rest.headers).map(([name, value]) => [name, [value]]));
  const request = Object.assign(Readable.from(body ? [body] : []), rest, { headersDistinct, socket, cancelled });
  const response = new Captured();
  const url = urlOf(request.url);
  const { node, params } = match(server.root, segmentsOf(url.pathname)) ?? {};
  const started = performance.now();
  const closed = new Promise((done) => response.on('close', done));
  // A literal segment can win over the tool's parameter; then this is another handler's URL.
  if (handlerOf(node, request.method) !== tool.path) {
    fail(request, response, 404, { error: 'not_found', path: url.pathname });
  } else {
    try {
      await run({ ...server, streamAfter: null }, request, response, url, tool.path, params);
    } catch (error) {
      server.log(`error: ${request.method} ${request.url}: ${error.message}`);
      fail(request, response, 500, { error: 'internal_error' });
    }
  }
  await closed;
  if (!response.writableFinished) throw new Error(`${tool.path} could not be read`);
  const status = response.statusCode;
  server.log(`mcp: ${request.method} ${request.url} ${status} ${((performance.now() - started) / 1000).toFixed(3)}s`);
  return { content: [contentOf(response, url.pathname)], isError: status >= 400, _meta: { 'fsrouter/status': status } };
}

/* MCP messages (MCP §6) */

const MCP_VERSION = '1.0.0';
const REVISION = '2026-07-28';
const EARLIER = ['2025-11-25', '2025-06-18'];
const REVISIONS = [REVISION, ...EARLIER];
const META = 'io.modelcontextprotocol/';

/** An error to answer with: `code` is JSON-RPC's, `status` HTTP's. */
class RpcError extends Error {
  constructor(code, message, status = 200, data = undefined) {
    super(message);
    Object.assign(this, { code, status, data });
  }
}

const reply = (id, result) => ({ jsonrpc: '2.0', id, result });
const errorReply = (id, { code, message, data }) => ({
  jsonrpc: '2.0',
  ...(id === undefined ? {} : { id }),
  error: { code, message, ...(data === undefined ? {} : { data }) },
});

function parseMessage(text) {
  let message;
  try {
    message = JSON.parse(text);
  } catch {
    throw new RpcError(-32700, 'Parse error', 400);
  }
  const { id, method, params } = isObject(message) ? message : {};
  const idFits = id === undefined || isText(id) || Number.isInteger(id);
  if (message?.jsonrpc !== '2.0' || !isText(method) || !idFits || !(params === undefined || isObject(params)))
    throw new RpcError(-32600, 'Invalid request: expected one JSON-RPC request or notification', 400);
  return message;
}

/** The metadata that revision 2026-07-28 wants in each request. */
function checkMeta({ params }) {
  const version = params?._meta?.[`${META}protocolVersion`];
  if (version === undefined)
    throw new RpcError(-32602, `Missing _meta ${META}protocolVersion. Supported: ${REVISIONS.join(', ')}`, 400);
  if (!REVISIONS.includes(version))
    throw new RpcError(-32022, 'Unsupported protocol version', 400, { supported: REVISIONS, requested: version });
  if (!isObject(params._meta[`${META}clientCapabilities`]))
    throw new RpcError(-32602, `Missing _meta ${META}clientCapabilities`, 400);
}

const unwrap = (value) => {
  const [, encoded] = value?.match(/^=\?base64\?(.*)\?=$/) ?? [];
  return encoded === undefined ? value : Buffer.from(encoded, 'base64').toString();
};

/** The headers that revision 2026-07-28 wants to match the message. */
function checkHeaders({ method, params }, headers) {
  const expected = { 'MCP-Protocol-Version': params?._meta?.[`${META}protocolVersion`], 'Mcp-Method': method };
  if (method === 'tools/call') expected['Mcp-Name'] = params?.name;
  for (const [name, value] of Object.entries(expected)) {
    const header = headers[name.toLowerCase()];
    if (header === undefined) throw new RpcError(-32020, `Header mismatch: ${name} is missing`, 400);
    if (value !== undefined && unwrap(header) !== value)
      throw new RpcError(-32020, `Header mismatch: ${name} '${header}' does not match the body`, 400);
  }
}

/** The result for one request. `earlier` is for a client that opened with `initialize`. */
async function resultOf(server, { method, params = {} }, { earlier, socket, cancelled }) {
  const { root, rootProblem, tools } = currentTools(server);
  const serverInfo = { name: root?.name ?? 'fsrouter', version: MCP_VERSION };
  const instructions = [SINGLE_USER, root?.instructions].filter(Boolean).join('\n\n');
  const capabilities = { tools: {} };
  const complete = ({ _meta, ...result }) => ({ resultType: 'complete', ...result, _meta: { ..._meta, [`${META}serverInfo`]: serverInfo } });
  const uncached = { ttlMs: 0, cacheScope: 'private' };
  if (method === 'server/discover') return complete({ supportedVersions: REVISIONS, capabilities, instructions, ...uncached });
  if (earlier && method === 'initialize') {
    const protocolVersion = EARLIER.includes(params.protocolVersion) ? params.protocolVersion : EARLIER[0];
    return { protocolVersion, capabilities, serverInfo, instructions };
  }
  if (earlier && method === 'ping') return {};
  if (method !== 'tools/list' && method !== 'tools/call')
    throw new RpcError(-32601, `Method not found: ${method}`, earlier ? 200 : 404);
  if (!root) throw new RpcError(-32603, rootProblem ?? `there is no ${join(server.routeDir, DEFINITION)}`);
  if (method === 'tools/list') return complete({ tools: tools.map((tool) => tool.definition), ...uncached });
  const { name, arguments: given = {} } = params;
  if (!isText(name)) throw new RpcError(-32602, 'Invalid params: name must be text');
  if (!isObject(given)) throw new RpcError(-32602, 'Invalid params: arguments must be an object');
  const tool = tools.find((each) => each.definition.name === name);
  if (!tool) throw new RpcError(-32602, `Unknown tool: ${name}`);
  return complete(await callTool(server, tool, given, socket, cancelled));
}

/** The error to send: any other one is a mistake in here, or a file that went away. */
function asRpcError(server, error) {
  if (error instanceof RpcError) return error;
  server.log(`error: mcp: ${error.message}`);
  return new RpcError(-32603, 'Internal error');
}

/** Whether a page at this `Origin` is on this computer. */
export function originAllowed(origin) {
  if (origin === undefined) return true;
  const host = URL.canParse(origin) ? new URL(origin).hostname : '';
  return host === 'localhost' || host === '[::1]' || /^127\.\d+\.\d+\.\d+$/.test(host);
}

/** One message over HTTP (MCP §7.1). */
async function answerMcp(server, request, response) {
  const answerWith = (status, message) => send(request, response, status, 'application/json', JSON.stringify(message));
  let id;
  try {
    if (!originAllowed(request.headers.origin)) throw new RpcError(-32600, 'Origin is not on this computer', 403);
    const message = parseMessage(await new Response(Readable.toWeb(request)).text());
    ({ id } = message);
    if (id === undefined) return response.writeHead(202).end();
    const { headers } = request;
    const modern = message.params?._meta?.[`${META}protocolVersion`] !== undefined;
    const earlier = !modern && (message.method === 'initialize' || EARLIER.includes(headers['mcp-protocol-version']));
    if (!earlier) {
      const version = headers['mcp-protocol-version'];
      if (!modern && version !== undefined && !REVISIONS.includes(version))
        throw new RpcError(-32022, 'Unsupported protocol version', 400, { supported: REVISIONS, requested: version });
      checkHeaders(message, headers);
      checkMeta(message);
    }
    // For earlier clients a lost connection does not mean that the call is cancelled.
    const cancel = new AbortController();
    if (!earlier) response.on('close', () => response.writableFinished || cancel.abort());
    return answerWith(200, reply(id, await resultOf(server, message, { earlier, socket: request.socket, cancelled: cancel.signal })));
  } catch (caught) {
    const error = asRpcError(server, caught);
    return answerWith(error.status, errorReply(id, error));
  }
}

/* The server */

/** §6.1.1: `host:port`, `:port` or `[ipv6]:port`. */
export function parseListen(text) {
  const [, ipv6, name, port] = text.match(/^(?:\[([^\]]+)\]|([^:]*)):(\d{1,5})$/) ?? [];
  if (port === undefined || Number(port) > 65535) throw new Error(`invalid LISTEN_ADDR: ${text}`);
  return { host: ipv6 ?? name, port: Number(port) };
}

/** The entries of ALLOWED_HOSTS, or null when it is not set. One that names nothing is a mistake, not "any". */
export function parseHosts(text) {
  if (text === undefined || text === null) return null;
  const hosts = (Array.isArray(text) ? text : text.split(',')).map((host) => host.trim().toLowerCase()).filter(Boolean);
  if (!hosts.length) throw new Error('invalid ALLOWED_HOSTS: it names no host');
  return hosts;
}

/** STREAM_AFTER in seconds, or null when it is not set. */
export function parseStreamAfter(text) {
  if (text === undefined || text === null || text === '') return null;
  const seconds = Number(text);
  if (!(seconds >= 0 && seconds <= 86_400)) throw new Error(`invalid STREAM_AFTER: ${text}`);
  return seconds;
}

/** MCP_STDIO (MCP §7.2). */
export function parseStdio(text) {
  if (![undefined, '', '0', '1'].includes(text)) throw new Error(`invalid MCP_STDIO: ${text}`);
  return text === '1';
}

/** Finds the routes and the MCP tools, and logs them. `mcp` says whether MCP is on. */
function prepare(routeDir, options) {
  const { log } = options;
  const directory = resolve(routeDir);
  const root = newNode();
  scan(root, directory, [], [], log);
  logRoutes(root, log);
  const server = { ...options, root, routeDir: directory, children: new Set(), mcpProblems: new Set() };
  return { server, mcp: startMcp(server) };
}

/**
 * Serve `routeDir` and resolve once it is listening. Port 0 picks a free one, which `port` gives.
 * `close` is the graceful shutdown (§9). `log` takes each line that would go to stderr.
 * `allowedHosts` (§10.2) and `streamAfter` (§10.3) are off unless given.
 */
export async function serve({
  routeDir = './routes',
  listen = '127.0.0.1:8080',
  timeoutSeconds = 30,
  allowedHosts,
  streamAfter,
  log = toStderr,
} = {}) {
  const { host, port } = parseListen(listen);
  const http = createServer();
  const { server } = prepare(routeDir, {
    log,
    timeoutSeconds,
    allowedHosts: parseHosts(allowedHosts),
    streamAfter: parseStreamAfter(streamAfter),
    host,
    port: () => http.address()?.port,
  });
  http.on('request', async (request, response) => {
    const started = performance.now();
    response.on('close', () =>
      log(`${request.method} ${request.url} ${response.statusCode} ${((performance.now() - started) / 1000).toFixed(3)}s`),
    );
    try {
      await answer(server, request, response);
    } catch (error) {
      log(`error: ${request.method} ${request.url}: ${error.message}`);
      if (response.headersSent) response.destroy();
      else fail(request, response, 500, { error: 'internal_error' });
    }
  });
  await new Promise((ready, reject) => {
    http.once('error', reject);
    http.listen({ port, ...(host ? { host } : {}) }, ready);
  });
  const close = () =>
    new Promise((closed) => {
      const deadline = setTimeout(() => {
        for (const child of server.children) child.kill('SIGKILL');
        http.closeAllConnections();
      }, SHUTDOWN_MS);
      http.close(() => {
        clearTimeout(deadline);
        closed();
      });
      http.closeIdleConnections();
    });
  return { port: http.address().port, close };
}

/** The lines of a stream. Not `readline`, which also ends a line where JSON may hold a U+2028. */
async function* linesOf(input) {
  let parts = [];
  for await (const chunk of input.setEncoding('utf8')) {
    const [first, ...rest] = chunk.split('\n');
    parts.push(first);
    for (const piece of rest) {
      yield parts.join('');
      parts = [piece];
    }
  }
  yield parts.join('');
}

/**
 * Speak MCP on `input` and `output` (MCP §7.2) instead of listening. `closed` resolves once the input
 * has ended, or `close` was called, and the shutdown (§9) is done.
 */
export function serveStdio({
  routeDir = './routes',
  timeoutSeconds = 30,
  input = process.stdin,
  output = process.stdout,
  log = toStderr,
} = {}) {
  const { server, mcp } = prepare(routeDir, { log, timeoutSeconds, streamAfter: null });
  if (!mcp) throw new Error(`MCP_STDIO needs ${join(server.routeDir, DEFINITION)}`);
  const running = new Map();
  let opened = false;
  // The client may leave before it has read everything.
  output.on('error', () => {});
  const write = (message) => output.write(`${JSON.stringify(message)}\n`);

  const handle = async (line) => {
    let message = {};
    const cancel = new AbortController();
    try {
      message = parseMessage(line);
      const { id, method, params } = message;
      if (id === undefined) {
        if (method === 'notifications/cancelled') running.get(params?.requestId)?.cancel.abort();
        return;
      }
      running.set(id, { cancel });
      opened ||= method === 'initialize';
      const earlier = opened && params?._meta?.[`${META}protocolVersion`] === undefined;
      if (!earlier) checkMeta(message);
      const result = await resultOf(server, message, { earlier, socket: null, cancelled: cancel.signal });
      if (!cancel.signal.aborted) write(reply(id, result));
    } catch (error) {
      if (!cancel.signal.aborted) write(errorReply(message.id, asRpcError(server, error)));
    } finally {
      if (running.get(message.id)?.cancel === cancel) running.delete(message.id);
    }
  };

  const calls = new Set();
  const read = async () => {
    for await (const line of linesOf(input)) {
      if (!line.trim()) continue;
      const call = handle(line).finally(() => calls.delete(call));
      calls.add(call);
    }
  };
  const ended = read().catch((error) => error.code === 'ERR_STREAM_PREMATURE_CLOSE' || log(`error: mcp: ${error.message}`));
  const closed = ended.then(async () => {
    const atMost = async (milliseconds, work) => {
      let timer;
      await Promise.race([work, new Promise((done) => (timer = setTimeout(done, milliseconds)))]);
      clearTimeout(timer);
    };
    await atMost(SHUTDOWN_MS, Promise.all(calls));
    for (const child of server.children) child.kill('SIGKILL');
    // Not for long: the client may have stopped reading.
    await atMost(1000, new Promise((done) => output.write('', done)));
  });
  return {
    closed,
    close: () => {
      input.destroy();
      return closed;
    },
  };
}

async function main() {
  const { ROUTE_DIR, LISTEN_ADDR, COMMAND_TIMEOUT, ALLOWED_HOSTS, STREAM_AFTER, MCP_STDIO } = process.env;
  const listen = LISTEN_ADDR || '127.0.0.1:8080';
  const routeDir = ROUTE_DIR || './routes';
  const seconds = Number.parseInt(COMMAND_TIMEOUT, 10);
  const timeoutSeconds = seconds > 0 ? seconds : 30;
  try {
    if (parseStdio(MCP_STDIO)) {
      const server = serveStdio({ routeDir, timeoutSeconds });
      toStderr('speaking MCP on stdin and stdout');
      toStderr(SINGLE_USER);
      for (const signal of ['SIGINT', 'SIGTERM']) process.once(signal, server.close);
      await server.closed;
      process.exit(0);
    }
    const server = await serve({
      routeDir,
      listen,
      timeoutSeconds,
      allowedHosts: ALLOWED_HOSTS || undefined,
      streamAfter: STREAM_AFTER,
    });
    toStderr(`listening on ${listen}`);
    toStderr(SINGLE_USER);
    if (!/^(127\.|localhost:|\[::1\]:)/.test(listen))
      toStderr(`LISTEN_ADDR=${listen} also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.`);
    for (const signal of ['SIGINT', 'SIGTERM'])
      process.once(signal, async () => {
        toStderr('shutting down');
        await server.close();
        process.exit(0);
      });
  } catch (error) {
    toStderr(`fsrouter: ${error.message}`);
    process.exitCode = 1;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) await main();
