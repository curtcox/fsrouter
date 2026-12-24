/** The checks of spec/MCP.md §9, by number: `node --test node/fsrouter.mcp.test.mjs` from the repository root. */
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { originAllowed, parseStdio, serve, toolName } from './fsrouter.mjs';

const SENTENCE =
  'fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.';
const REVISION = '2026-07-28';
const META = 'io.modelcontextprotocol/';
const meta = { [`${META}protocolVersion`]: REVISION, [`${META}clientCapabilities`]: {} };

/** What the handler was given, except what differs between any two requests. */
const REPORT = `#!/usr/bin/env node
let input = '';
process.stdin.on('data', (chunk) => (input += chunk)).on('end', () => {
  const given = Object.entries(process.env).filter(([name]) =>
    /^(REQUEST_|QUERY_|PARAM_|CONTENT_|HTTP_X|SERVER_)/.test(name));
  console.log(JSON.stringify({ ...Object.fromEntries(given), input, remote: process.env.REMOTE_ADDR, cwd: process.cwd() }));
});
`;
const sh = (code) => `#!/bin/sh\n${code}\n`;

const trees = [];
const open = [];
test.after(async () => {
  await Promise.all(open.map((server) => server.close()));
  for (const tree of trees) rmSync(tree, { recursive: true });
});

/** A route directory with these files. Text that starts with `#!` is executable, and objects are JSON. */
function tree(files) {
  const dir = mkdtempSync(join(tmpdir(), 'fsrouter-mcp-'));
  trees.push(dir);
  const put = (name, content) => {
    const path = join(dir, name);
    mkdirSync(dirname(path), { recursive: true });
    const text = typeof content === 'string' || Buffer.isBuffer(content) ? content : JSON.stringify(content);
    writeFileSync(path, text);
    chmodSync(path, String(text).startsWith('#!') ? 0o755 : 0o644);
  };
  for (const [name, content] of Object.entries(files)) put(name, content);
  return { dir, put };
}

/** Serves the files and gives what a test needs to ask them something. */
async function start(files, options = {}) {
  const { dir, put } = tree(files);
  const log = [];
  const server = await serve({ routeDir: dir, listen: '127.0.0.1:0', log: (line) => log.push(line), ...options });
  open.push(server);
  const http = (path, { method = 'GET', headers = {}, body } = {}) =>
    new Promise((resolve, reject) => {
      const sent = request({ host: '127.0.0.1', port: server.port, path, method, headers, agent: false }, async (response) => {
        let text = '';
        for await (const chunk of response) text += chunk;
        resolve({ status: response.statusCode, headers: response.headers, text });
      });
      sent.on('error', reject);
      sent.end(body);
    });
  const post = async (message, headers = {}) => {
    const { status, text } = await http('/mcp.json', {
      method: 'POST',
      headers: {
        'MCP-Protocol-Version': REVISION,
        'Mcp-Method': message.method,
        ...(message.params?.name ? { 'Mcp-Name': message.params.name } : {}),
        ...headers,
      },
      body: JSON.stringify(message),
    });
    return { status, ...(text ? JSON.parse(text) : {}) };
  };
  const ask = (method, params = {}) => post({ jsonrpc: '2.0', id: 1, method, params: { ...params, _meta: meta } });
  const call = async (name, args) => {
    const answer = await ask('tools/call', { name, arguments: args });
    if (answer.error) return answer;
    const { content, isError, _meta } = answer.result;
    return { content, text: content[0].text, isError, status: _meta['fsrouter/status'] };
  };
  const tools = async () => (await ask('tools/list')).result.tools;
  const names = async () => (await tools()).map((tool) => tool.name);
  return { dir, put, log, http, post, ask, call, tools, names, url: `http://127.0.0.1:${server.port}/mcp.json` };
}

const include = { default: 'include' };

test('1: without a root file nothing is different', async () => {
  const { http, log } = await start({ 'users/GET': 'x', 'users/mcp.json': 'not JSON' });
  assert.equal((await http('/mcp.json')).status, 404);
  assert.equal((await http('/mcp.json', { method: 'POST', body: '{}' })).status, 404);
  assert.equal((await http('/users/mcp.json')).text, 'not JSON');
  assert.ok(!log.some((line) => /^mcp/i.test(line)));
});

test('2, 5: "include" offers every handler, described from its route', async () => {
  const { tools, log } = await start({
    'mcp.json': include,
    GET: 'home',
    health: sh('echo ok'),
    'notes.txt': 'not a handler',
    'users/:id/GET': REPORT,
    'users/:id/DELETE': REPORT,
    'users/:id/HEAD': REPORT,
    'users/OPTIONS': REPORT,
    'other/mcp.json': { servers: 'of another program' },
  });
  const found = await tools();
  assert.deepEqual(found.map(({ name, description }) => [name, description]), [
    ['get', 'GET /'],
    ['health', '/health'],
    ['delete_users_by_id', 'DELETE /users/:id'],
    ['get_users_by_id', 'GET /users/:id'],
  ]);
  // The example in MCP §4.1.
  assert.deepEqual(found[3].inputSchema, {
    type: 'object',
    properties: {
      path: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'], additionalProperties: false },
      query: { type: 'object' },
    },
    required: ['path'],
    additionalProperties: false,
  });
  assert.equal(found[3].annotations, undefined);
  assert.deepEqual(Object.keys(found[1].inputSchema.properties), ['query', 'body', 'method']);
  assert.ok(log.includes('MCP  delete_users_by_id  →  DELETE /users/:id'));
  assert.ok(log.includes('MCP  health  →  * /health'));
  assert.equal(toolName('*', '/reports/daily.py'), 'reports_daily_py');
});

test('3, 4: "exclude" offers only what has an entry, and false leaves a handler out', async () => {
  const files = { a: sh('echo a'), b: sh('echo b'), 'sub/GET': 'x', 'sub/HEAD': 'x', 'sub/POST': 'x' };
  const excluding = await start({
    ...files,
    'mcp.json': { default: 'exclude', tools: { a: true } },
    'sub/mcp.json': { tools: { GET: {}, HEAD: true, POST: false } },
  });
  assert.deepEqual(await excluding.names(), ['a', 'get_sub', 'head_sub']);
  const including = await start({ ...files, 'mcp.json': { default: 'include', tools: { a: false } } });
  assert.deepEqual(await including.names(), ['b', 'get_sub', 'post_sub']);
  const { error } = await including.call('a', {});
  assert.deepEqual(error, { code: -32602, message: 'Unknown tool: a' });
  assert.equal((await including.http('/a')).text, 'a\n');
});

test('6: an entry replaces what the route would say', async () => {
  const body = { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] };
  const { tools, call } = await start({
    'mcp.json': { default: 'exclude', tools: { run: { method: 'PUT', contentType: 'text/csv' } } },
    run: REPORT,
    'users/:id/POST': REPORT,
    'users/:id/mcp.json': {
      tools: {
        POST: {
          name: 'rename',
          title: 'Rename',
          description: 'Rename a user.',
          path: { type: 'object', properties: { id: { type: 'integer' } } },
          query: false,
          headers: { type: 'object', properties: { 'X-Why': { type: 'string' } }, required: ['X-Why'] },
          body,
          annotations: { idempotentHint: true },
        },
      },
    },
  });
  const [run, rename] = await tools();
  assert.deepEqual(Object.keys(run.inputSchema.properties), ['query', 'body']);
  assert.deepEqual(rename, {
    name: 'rename',
    title: 'Rename',
    description: 'Rename a user.',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'object', properties: { id: { type: 'integer' } }, required: ['id'], additionalProperties: false },
        headers: { type: 'object', properties: { 'X-Why': { type: 'string' } }, required: ['X-Why'] },
        body,
      },
      required: ['path', 'headers', 'body'],
      additionalProperties: false,
    },
    annotations: { idempotentHint: true },
  });
  const given = JSON.parse((await call('rename', { path: { id: 7 }, headers: { 'X-Why': 'typo' }, body: { name: 'Ada' } })).text);
  assert.deepEqual([given.PARAM_ID, given.HTTP_X_WHY, given.input], ['7', 'typo', '{"name":"Ada"}']);
  const csv = JSON.parse((await call('run', { body: 'a,b' })).text);
  assert.deepEqual([csv.REQUEST_METHOD, csv.CONTENT_TYPE, csv.input], ['PUT', 'text/csv', 'a,b']);
});

test('7: tools that share a name, or have one too long, are left out and logged', async () => {
  const long = 'x'.repeat(65);
  const { names, log } = await start({ 'mcp.json': include, 'a_b/GET': 'x', 'a/b/GET': 'x', c: sh(''), [long]: sh('') });
  assert.deepEqual(await names(), ['c']);
  assert.ok(log.includes('mcp: tool name get_a_b is not unique, so MCP leaves out: GET /a/b, GET /a_b'));
  assert.equal(log.filter((line) => line.includes('is too long')).length, 1, 'logged once, not for each request');
});

test('8: a call gives the handler what the same HTTP request does', async () => {
  const { call, http } = await start({ 'mcp.json': include, 'users/:user-id/a b/POST': REPORT });
  const viaMcp = await call('post_users_by_user-id_a_b', {
    path: { 'user-id': 'a/b ü?' },
    query: { 'per-page': 20, tag: ['x', 'y&z'], on: true },
    body: { name: 'Ada' },
  });
  const viaHttp = await http('/users/a%2Fb%20%C3%BC%3F/a%20b?per-page=20&tag=x&tag=y%26z&on=true', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'Content-Length': '14' },
    body: '{"name":"Ada"}',
  });
  const [given, expected] = [JSON.parse(viaMcp.text), JSON.parse(viaHttp.text)];
  for (const each of [given, expected]) {
    assert.match(each.remote, /^(::ffff:)?127\.0\.0\.1:\d+$/);
    delete each.remote;
  }
  assert.deepEqual(given, expected);
  assert.deepEqual([given.PARAM_USER_ID, given.QUERY_PER_PAGE, given.QUERY_TAG], ['a/b ü?', '20', 'x']);
  assert.deepEqual([viaMcp.status, viaMcp.isError], [200, false]);
});

test('9: a handler of all methods gets GET without a body, POST with one, or the method asked for', async () => {
  const { call } = await start({ 'mcp.json': include, any: REPORT });
  const method = async (args) => JSON.parse((await call('any', args)).text).REQUEST_METHOD;
  assert.equal(await method({}), 'GET');
  assert.equal(await method({ body: '' }), 'POST');
  assert.equal(await method({ method: 'DELETE' }), 'DELETE');
});

test('10: exit codes, a timeout and a handler that cannot start', async () => {
  const { call } = await start(
    {
      'mcp.json': include,
      one: sh('echo bad; echo log >&2; exit 1'),
      two: sh('echo broken >&2; exit 2'),
      slow: sh('sleep 20 & wait'),
      missing: '#!/no/such/interpreter\n',
      quiet: sh(''),
    },
    { timeoutSeconds: 1, streamAfter: 0 },
  );
  const [one, two, slow, missing, quiet] = await Promise.all(['one', 'two', 'slow', 'missing', 'quiet'].map((name) => call(name, {})));
  const outcome = ({ isError, status, text }) => [isError, status, text];
  assert.deepEqual(outcome(one), [true, 400, 'bad\n']);
  assert.deepEqual(outcome(two), [true, 500, 'broken\n']);
  assert.deepEqual(outcome(slow), [true, 504, '{"error":"handler_timeout","timeout_seconds":1}']);
  assert.deepEqual([missing.status, JSON.parse(missing.text).error], [502, 'exec_failed']);
  assert.deepEqual(outcome(quiet), [false, 200, '']);
});

test('MCP §4.4: static handlers, and output that is not text', async () => {
  const png = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0xff]);
  const { call } = await start({
    'mcp.json': include,
    'page/GET': '\ufeffhéllo',
    'raw/GET': png,
    out: "#!/usr/bin/env node\nprocess.stdout.write(Buffer.from([255, 0]));\n",
  });
  assert.equal((await call('get_page', {})).text, '\ufeffhéllo');
  const octets = 'application/octet-stream';
  assert.deepEqual((await call('get_raw', {})).content, [
    { type: 'resource', resource: { uri: 'fsrouter:/raw', mimeType: octets, blob: png.toString('base64') } },
  ]);
  assert.deepEqual((await call('out', {})).content[0].resource, { uri: 'fsrouter:/out', mimeType: octets, blob: '/wA=' });
});

test('11: arguments that do not fit are reported, and nothing runs', async () => {
  const { call, dir } = await start({
    'mcp.json': include,
    'users/:id/POST': sh('touch ran'),
    'users/:id/mcp.json': { tools: { POST: { body: { type: 'object' }, headers: { type: 'object' } } } },
    any: sh('touch ran'),
  });
  const path = { id: '1' };
  const wrong = [
    [{}, 'path.id is required'],
    [{ id: '1' }, 'unknown argument id; expected path, query, headers, body'],
    [{ path: '1' }, 'path must be an object'],
    [{ path: { id: null }, body: {} }, 'path.id must be text, a number or a boolean'],
    [{ path: { id: '1', x: '2' }, body: {} }, 'unknown parameter path.x'],
    [{ path: { id: '\ud800' }, body: {} }, 'path.id is not valid Unicode'],
    [{ path }, 'body is required'],
    [{ path, body: {}, query: { a: {} } }, 'query.a must be text, a number, a boolean or an array of these'],
    [{ path, body: {}, headers: { 'Content-Type': 'x' } }, 'headers.Content-Type is not allowed'],
    [{ path, body: {}, headers: { 'X-A': 'a\r\nb' } }, 'headers.X-A must be one line of text, a number or a boolean'],
  ];
  for (const [args, message] of wrong) {
    const { text, isError, status } = await call('post_users_by_id', args);
    assert.deepEqual([JSON.parse(text), isError, status], [{ error: 'invalid_arguments', message }, true, undefined]);
  }
  assert.match((await call('any', { method: 'HEAD' })).text, /method must be one of/);
  assert.ok(!existsSync(join(dir, 'users/:id/ran')) && !existsSync(join(dir, 'ran')));
});

test('12: a parameter value reaches neither another handler nor another segment', async () => {
  const { call, http } = await start({
    'mcp.json': include,
    'users/:id/GET': REPORT,
    'users/admin/GET': sh('echo admin'),
    'users/admin/mcp.json': { tools: { GET: false } },
    'users/new/POST': 'x',
  });
  for (const id of ['', '.', '..', '../admin', 'a/../b', '..\\b', 'a\0b'])
    assert.equal(JSON.parse((await call('get_users_by_id', { path: { id } })).text).error, 'invalid_arguments', JSON.stringify(id));
  for (const id of ['admin', 'new']) {
    const { text, isError, status } = await call('get_users_by_id', { path: { id } });
    assert.deepEqual([JSON.parse(text), isError, status], [{ error: 'not_found', path: `/users/${id}` }, true, 404]);
  }
  const { text } = await call('get_users_by_id', { path: { id: '1?x=2#/%2e' } });
  assert.deepEqual([JSON.parse(text).PARAM_ID, JSON.parse(text).QUERY_STRING], ['1?x=2#/%2e', '']);
  assert.equal((await http('/users/admin')).text, 'admin\n');
});

test('13: an invalid file stops startup, and the log names each one', async () => {
  const entry = (tool) => ({ default: 'include', tools: { run: tool } });
  const wrong = [
    ['', /JSON/],
    ['[]', /one JSON object/],
    [Buffer.from([0x7b, 0xff, 0x7d]), /not valid/],
    [{}, /"default" must be/],
    [{ default: 'all' }, /"default" must be/],
    [{ ...include, tolls: {} }, /unknown field "tolls"/],
    [{ ...include, tools: { rnu: false } }, /"rnu": there is no such file/],
    [{ ...include, tools: { '../run': false } }, /there is no such file/],
    [{ ...include, tools: { 'mcp.json': true } }, /not a handler/],
    [entry('yes'), /true, false or an object/],
    [entry({ nmae: 'x' }), /unknown field "nmae"/],
    [entry({ name: 'a b' }), /"name" must be 1 to 64/],
    [entry({ query: { type: 'string' } }), /"query" must be/],
    [entry({ query: true }), /"query" must be/],
    [entry({ path: { type: 'object', properties: { id: {} } } }), /"id", which is no parameter/],
    [entry({ headers: { type: 'object', properties: { 'content-type': {} } } }), /cannot have content-type/],
    [entry({ method: 'FETCH' }), /"method" must be/],
  ];
  for (const [content, expected] of wrong) {
    const { dir } = tree({ 'mcp.json': content, run: sh('') });
    await assert.rejects(serve({ routeDir: dir, listen: '127.0.0.1:0', log: () => {} }), expected);
  }
  const { dir } = tree({ 'mcp.json': include, 'a/GET': 'x', 'a/mcp.json': include, 'b/GET': 'x', 'b/mcp.json': { tools: { GET: { method: 'GET' } } } });
  const log = [];
  await assert.rejects(serve({ routeDir: dir, listen: '127.0.0.1:0', log: (line) => log.push(line) }), /2 files/);
  assert.ok(log.some((line) => line.includes(join('a', 'mcp.json: unknown field "default"'))));
  assert.ok(log.some((line) => line.includes(join('b', 'mcp.json: tools: "GET": "method" is only for'))));
});

test('14, 15: edits show in the next request, and an invalid file takes away its tools only', async () => {
  const { put, names, call, ask, http, log, dir } = await start({ a: sh('echo a'), 'sub/GET': 'x', 'sub/POST': 'x' });
  assert.equal((await http('/mcp.json', { method: 'POST' })).status, 404);
  put('mcp.json', include);
  assert.deepEqual(await names(), ['a', 'get_sub', 'post_sub']);
  put('sub/mcp.json', { tools: { POST: false } });
  assert.equal((await call('post_sub', {})).error.message, 'Unknown tool: post_sub');
  assert.deepEqual(await names(), ['a', 'get_sub']);

  put('sub/mcp.json', '{"tools": ');
  assert.deepEqual(await names(), ['a']);
  assert.deepEqual(await names(), ['a']);
  assert.equal(log.filter((line) => line.includes(join('sub', 'mcp.json: '))).length, 1);
  assert.equal((await http('/sub', { method: 'POST' })).text, 'x');

  // On disk, but not a route until the next start.
  put('sub/PUT', 'x');
  put('sub/mcp.json', { tools: { PUT: { name: 'later' } } });
  assert.deepEqual(await names(), ['a', 'get_sub', 'post_sub']);

  put('mcp.json', { default: 'maybe' });
  const { status, error } = await ask('tools/list');
  assert.deepEqual([status, error.code], [200, -32603]);
  assert.match(error.message, /mcp\.json: "default" must be/);
  assert.equal((await http('/a')).text, 'a\n');
  rmSync(join(dir, 'mcp.json'));
  assert.equal((await http('/mcp.json')).status, 404);
});

test('16: GET returns the file, POST speaks MCP, and there is no event stream', async () => {
  const { http, ask, post } = await start({ 'mcp.json': include, 'sub/GET': 'x', 'sub/mcp.json': {} });
  assert.deepEqual(JSON.parse((await http('/mcp.json')).text), include);
  assert.equal((await ask('tools/list')).status, 200);
  for (const options of [{ method: 'DELETE' }, { headers: { Accept: 'text/event-stream' } }]) {
    const { status, headers } = await http('/mcp.json', options);
    assert.deepEqual([status, headers.allow], [405, 'GET, POST']);
  }
  assert.equal((await http('/sub/mcp.json', { method: 'POST', body: 'x' })).text, '{}');
  assert.deepEqual(await post({ jsonrpc: '2.0', method: 'notifications/whatever' }), { status: 202 });
});

test('17: a page on another host cannot call tools', async () => {
  const { post } = await start({ 'mcp.json': include });
  const list = { jsonrpc: '2.0', id: 1, method: 'tools/list', params: { _meta: meta } };
  assert.equal((await post(list, { Origin: 'http://example.com:8080' })).status, 403);
  assert.equal((await post(list, { Origin: 'http://localhost:3000' })).status, 200);
  for (const origin of ['null', 'http://127.example.com', 'http://localhost.example.com', '']) assert.ok(!originAllowed(origin), origin);
  for (const origin of [undefined, 'http://127.0.0.1', 'http://[::1]:80']) assert.ok(originAllowed(origin), origin);
});

test('ALLOWED_HOSTS applies to MCP too', async () => {
  const { http } = await start({ 'mcp.json': include }, { allowedHosts: 'localhost' });
  assert.equal((await http('/mcp.json', { method: 'POST' })).status, 421);
});

test('19: discovery, and the errors that MCP defines', async () => {
  const { ask, post, http } = await start({ 'mcp.json': { ...include, name: 'mine', instructions: 'Notes.' } });
  const { result } = await ask('server/discover');
  assert.deepEqual(result, {
    resultType: 'complete',
    supportedVersions: [REVISION, '2025-11-25', '2025-06-18'],
    capabilities: { tools: {} },
    instructions: `${SENTENCE}\n\nNotes.`,
    ttlMs: 0,
    cacheScope: 'private',
    _meta: { [`${META}serverInfo`]: { name: 'mine', version: '1.0.0' } },
  });
  const outcome = async (promise) => {
    const { status, error } = await promise;
    return [status, error?.code];
  };
  const list = { jsonrpc: '2.0', id: 1, method: 'tools/list', params: { _meta: meta } };
  const old = { ...meta, [`${META}protocolVersion`]: '1900-01-01' };
  assert.deepEqual(await outcome(ask('prompts/list')), [404, -32601]);
  assert.deepEqual(await outcome(ask('ping')), [404, -32601]);
  assert.deepEqual(await outcome(ask('tools/call', { name: 'x', arguments: [] })), [200, -32602]);
  assert.deepEqual(await outcome(post(list, { 'Mcp-Method': 'tools/call' })), [400, -32020]);
  assert.deepEqual(await outcome(post(list, { 'MCP-Protocol-Version': '2025-11-25' })), [400, -32020]);
  assert.deepEqual(await outcome(post({ ...list, params: { _meta: old } }, { 'MCP-Protocol-Version': '1900-01-01' })), [400, -32022]);
  assert.deepEqual(await outcome(post({ ...list, params: {} })), [400, -32602]);
  assert.deepEqual(await outcome(post({ ...list, id: null })), [400, -32600]);
  const { status, text } = await http('/mcp.json', { method: 'POST', body: '{' });
  assert.deepEqual([status, JSON.parse(text).error.code], [400, -32700]);
  // A name that a header can hold only when encoded.
  const encoded = `=?base64?${Buffer.from('ü').toString('base64')}?=`;
  const call = { ...list, method: 'tools/call', params: { name: 'ü', _meta: meta } };
  assert.deepEqual((await post(call, { 'Mcp-Name': encoded })).error.message, 'Unknown tool: ü');
});

test('MCP §6.1: clients that open with a handshake', async () => {
  const { post } = await start({ 'mcp.json': include, hi: sh('echo hi') });
  const plain = async (version, method, params) => {
    const headers = { 'MCP-Protocol-Version': version };
    const { status, result, error } = await post({ jsonrpc: '2.0', id: 1, method, params }, headers);
    return { status, result, error };
  };
  for (const [asked, given] of [['2025-06-18', '2025-06-18'], ['2024-11-05', '2025-11-25']]) {
    const { result } = await plain(asked, 'initialize', { protocolVersion: asked, capabilities: {} });
    assert.deepEqual([result.protocolVersion, result.capabilities, result.instructions], [given, { tools: {} }, SENTENCE]);
  }
  assert.deepEqual((await plain('2025-11-25', 'ping')).result, {});
  assert.equal((await plain('2025-11-25', 'tools/list')).result.tools[0].name, 'hi');
  assert.equal((await plain('2025-11-25', 'tools/call', { name: 'hi' })).result.content[0].text, 'hi\n');
  assert.deepEqual((await plain('2025-11-25', 'prompts/list')).status, 200);
});

const pause = (ms) => new Promise((done) => setTimeout(done, ms));

test('a client that goes away stops its call', async () => {
  const { url, dir } = await start({ 'mcp.json': include, slow: sh('touch began; sleep 1; touch ended') });
  const leaving = new AbortController();
  const body = JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: 'slow', _meta: meta } });
  const headers = { 'MCP-Protocol-Version': REVISION, 'Mcp-Method': 'tools/call', 'Mcp-Name': 'slow' };
  const asked = fetch(url, { method: 'POST', headers, body, signal: leaving.signal });
  while (!existsSync(join(dir, 'began'))) await pause(20);
  leaving.abort();
  await assert.rejects(asked);
  await pause(1300);
  assert.ok(!existsSync(join(dir, 'ended')));
});

/* stdio */

const program = fileURLToPath(new URL('fsrouter.mjs', import.meta.url));

/** Runs fsrouter over stdio, sends the lines, and closes the input once `until` answers have come. */
function talk(dir, lines, { until = lines.length, env = {} } = {}) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [program], { env: { ...process.env, ROUTE_DIR: dir, MCP_STDIO: '1', ...env } });
    let [out, err] = ['', ''];
    const finish = () => out.split('\n').length > until && child.stdin.end();
    child.stdout.setEncoding('utf8').on('data', (chunk) => {
      out += chunk;
      finish();
    });
    child.stderr.on('data', (chunk) => (err += chunk));
    child.stdin.on('error', () => {});
    child.on('close', (code) => resolve({ code, out, err }));
    child.stdin.write(lines.map((line) => `${typeof line === 'string' ? line : JSON.stringify(line)}\n`).join(''));
    finish();
  });
}
const message = (id, method, params = {}) => ({ jsonrpc: '2.0', id, method, params: { ...params, _meta: meta } });

test('18: over stdio, stdout holds only messages, and the end of input ends the server', async () => {
  const { dir } = tree({ 'mcp.json': include, any: REPORT, noisy: sh('echo loud >&2; cat; echo done'), slow: sh('sleep 0.5; echo slow') });
  const { code, out, err } = await talk(
    dir,
    [
      message(1, 'server/discover'),
      message(2, 'tools/list'),
      message('slow', 'tools/call', { name: 'slow' }),
      message(3, 'tools/call', { name: 'any', arguments: { body: 'a\u2028b' } }),
      message(4, 'tools/call', { name: 'noisy' }),
      { jsonrpc: '2.0', id: 5, method: 'tools/list' },
      'nonsense',
    ],
    // Input ends while `slow` still runs; it is answered all the same.
    { until: 6, env: { LISTEN_ADDR: 'not used' } },
  );
  assert.equal(code, 0, err);
  const answers = out.trimEnd().split('\n').map((line) => JSON.parse(line));
  const answer = (id) => answers.find((each) => each.id === id);
  assert.equal(answers.length, 7);
  assert.ok(answer(1).result.instructions.startsWith(SENTENCE));
  assert.deepEqual(answer(2).result.tools.map((tool) => tool.name), ['any', 'noisy', 'slow']);
  const given = JSON.parse(answer(3).result.content[0].text);
  assert.deepEqual([given.input, given.remote, given.SERVER_NAME, given.SERVER_PORT], ['a\u2028b', '', '', '']);
  assert.equal(answer(4).result.content[0].text, 'done\n');
  assert.equal(answer(5).error.code, -32602);
  assert.match(answer(5).error.message, /2026-07-28/);
  assert.equal(answer(undefined).error.code, -32700);
  assert.equal(answers.at(-1).id, 'slow');
  for (const line of [SENTENCE, 'loud', 'MCP  any  →  * /any']) assert.ok(err.includes(line), line);
});

test('stdio: a handshake, and a cancelled call', async () => {
  const { dir } = tree({ 'mcp.json': include, slow: sh('sleep 1; touch ended') });
  const started = performance.now();
  const { code, out } = await talk(
    dir,
    [
      { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-11-25', capabilities: {} } },
      { jsonrpc: '2.0', method: 'notifications/initialized' },
      { jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: 'slow' } },
      { jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: 2 } },
      { jsonrpc: '2.0', id: 3, method: 'ping' },
    ],
    { until: 2 },
  );
  assert.equal(code, 0);
  assert.deepEqual(out.trimEnd().split('\n').map((line) => JSON.parse(line).id), [1, 3]);
  await pause(Math.max(0, 1500 - (performance.now() - started)));
  assert.ok(!existsSync(join(dir, 'ended')));
});

test('stdio needs a root file, and MCP_STDIO is 1 or 0', async () => {
  const { dir } = tree({ a: sh('') });
  const { code, out, err } = await talk(dir, []);
  assert.deepEqual([code, out], [1, '']);
  assert.match(err, /MCP_STDIO needs .*mcp\.json/);
  assert.deepEqual(['1', '0', '', undefined].map(parseStdio), [true, false, false, false]);
  assert.throws(() => parseStdio('yes'));
});
