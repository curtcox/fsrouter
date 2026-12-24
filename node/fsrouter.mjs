#!/usr/bin/env node
/**
 * fsrouter for Node 22 or later: a directory tree is the route table. One file, no dependencies.
 * The behavior is defined by spec/PROTOCOL.md; section numbers below refer to it.
 *
 * Run it (ROUTE_DIR, LISTEN_ADDR, COMMAND_TIMEOUT, ALLOWED_HOSTS and STREAM_AFTER configure it), or
 * import `serve`.
 */
import { spawn } from 'node:child_process';
import { closeSync, createReadStream, openSync, readdirSync, readSync, realpathSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { dirname, extname, join, resolve } from 'node:path';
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

function logRoutes(root, log) {
  const key = ({ route, method }) => `${route} ${method}`;
  for (const { method, route, path } of [...routesOf(root)].sort((a, b) => (key(a) < key(b) ? -1 : 1)))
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
    REMOTE_ADDR: `${request.socket.remoteAddress}:${request.socket.remotePort}`,
    SERVER_NAME: host || 'localhost',
    SERVER_PORT: String(port()),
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
    const timer = setTimeout(() => {
      late = true;
      child.kill('SIGKILL');
      // Do not wait for the pipes: a grandchild may still hold them.
      for (const stream of child.stdio) stream.destroy();
    }, server.timeoutSeconds * 1000);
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

async function answer(server, request, response) {
  if (!hostAllowed(server.allowedHosts, request.headers.host))
    return fail(request, response, 421, { error: 'misdirected_request' });
  // Not `new URL(request.url)` alone: it would resolve `..` before it can be refused.
  const [path] = request.url.split('?', 1);
  const segments = path.startsWith('/') ? segmentsOf(path) : null;
  if (!segments) return fail(request, response, 400, { error: 'invalid_path', path });
  const url = { pathname: path, search: request.url.slice(path.length) };
  url.searchParams = new URLSearchParams(url.search);
  const { node, params } = match(server.root, segments) ?? {};
  const handler =
    node?.handlers.get(request.method) ??
    (request.method === 'HEAD' ? node?.handlers.get('GET') : undefined) ??
    node?.implicit;
  if (handler) return run(server, request, response, url, handler, params);
  if (!node?.handlers.size) return fallback(server, request, response, url, segments);
  const allow = [...node.handlers.keys()].sort();
  return fail(request, response, 405, { error: 'method_not_allowed', allow }, { Allow: allow.join(', ') });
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
  const directory = resolve(routeDir);
  const root = newNode();
  scan(root, directory, [], [], log);
  logRoutes(root, log);
  const http = createServer();
  const server = {
    log,
    root,
    routeDir: directory,
    timeoutSeconds,
    allowedHosts: parseHosts(allowedHosts),
    streamAfter: parseStreamAfter(streamAfter),
    host,
    port: () => http.address()?.port,
    children: new Set(),
  };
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

async function main() {
  const { ROUTE_DIR, LISTEN_ADDR, COMMAND_TIMEOUT, ALLOWED_HOSTS, STREAM_AFTER } = process.env;
  const listen = LISTEN_ADDR || '127.0.0.1:8080';
  const seconds = Number.parseInt(COMMAND_TIMEOUT, 10);
  try {
    const server = await serve({
      routeDir: ROUTE_DIR || './routes',
      listen,
      timeoutSeconds: seconds > 0 ? seconds : 30,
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
