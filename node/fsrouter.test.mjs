/** What the shared suite does not cover: `node --test node/fsrouter.test.mjs` from the repository root. */
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { interpreter, isExecutable, parseListen, rangeOf, segmentsOf, serve } from './fsrouter.mjs';

const dir = mkdtempSync(join(tmpdir(), 'fsrouter-'));
const routes = join(dir, 'routes');
mkdirSync(join(routes, 'sub'), { recursive: true });
const file = (name, text, mode = 0o644) => {
  writeFileSync(join(dir, name), text);
  chmodSync(join(dir, name), mode);
  return join(dir, name);
};
file('secret.txt', 'SECRET');
file('routes/plain.txt', '0123456789');
file('routes/sub/<b>.txt', 'x');
const echo = file('routes/echo', '#!/usr/bin/env node\nprocess.stdin.pipe(process.stdout);\n', 0o755);
file('routes/broken', '#!/no/such/interpreter\n', 0o755);
file('routes/slow', '#!/bin/sh\nsleep 20 & wait\n', 0o755);
if (process.platform !== 'win32') symlinkSync(routes, join(routes, 'sub', 'loop'));

const server = await serve({ routeDir: routes, listen: '127.0.0.1:0', timeoutSeconds: 1 });
test.after(async () => {
  await server.close();
  rmSync(dir, { recursive: true });
});

/** Sends the path as it is; fetch would tidy it first. */
const ask = (path, { method = 'GET', headers = {}, body } = {}) =>
  new Promise((resolve, reject) => {
    const sent = request({ host: '127.0.0.1', port: server.port, path, method, headers, agent: false }, async (response) => {
      let text = '';
      for await (const chunk of response) text += chunk;
      resolve({ status: response.statusCode, headers: response.headers, text });
    });
    sent.on('error', reject);
    sent.end(body);
  });

test('never leaves the route directory, however the path is spelled', async () => {
  for (const path of ['/../secret.txt', '/..%2Fsecret.txt', '/sub%2F..%2F..%2Fsecret.txt', '/%2e%2e/secret.txt', '/..%5Csecret.txt', '/%', '/a%00b']) {
    const { status, text } = await ask(path);
    assert.equal(status, 400, path);
    assert.doesNotMatch(text, /SECRET/);
  }
  assert.equal((await ask('/sub%2Fanything')).status, 404);
  assert.deepEqual(segmentsOf('//a//b%20c/'), ['a', 'b c']);
});

test('a listing escapes names, and a symlink loop ends', async () => {
  const { text } = await ask('/sub');
  assert.match(text, /&#60;b&#62;\.txt/);
  assert.doesNotMatch(text, /<b>/);
});

test('a handler that cannot start is 502, and one that hangs is 504 at once', async () => {
  assert.equal((await ask('/broken')).status, 502);
  const started = performance.now();
  assert.equal((await ask('/slow')).status, 504);
  assert.ok(performance.now() - started < 5000);
});

test('pipes a large body both ways', async () => {
  const body = 'x'.repeat(3_000_000);
  assert.equal((await ask('/echo', { method: 'POST', body })).text, body);
});

test('files answer conditional and range requests', async () => {
  const { headers } = await ask('/plain.txt');
  assert.equal((await ask('/plain.txt', { headers: { 'If-Modified-Since': headers['last-modified'] } })).status, 304);
  const part = await ask('/plain.txt', { headers: { Range: 'bytes=2-4' } });
  assert.deepEqual([part.status, part.text, part.headers['content-range']], [206, '234', 'bytes 2-4/10']);
  assert.deepEqual([rangeOf('bytes=-3', 10), rangeOf('bytes=5-', 10), rangeOf('bytes=-', 10), rangeOf('bytes=10-', 10)], [[7, 9], [5, 9], null, 'unsatisfiable']);
});

test('reads the listen address, and refuses a wrong one', () => {
  assert.deepEqual(parseListen(':80'), { host: '', port: 80 });
  assert.deepEqual(parseListen('[::1]:80'), { host: '::1', port: 80 });
  for (const wrong of ['80', '::1:80', 'x:99999', '']) assert.throws(() => parseListen(wrong));
});

test('on Windows a #! line marks a handler and names its interpreter', () => {
  assert.ok(isExecutable(echo, statSync(echo), true));
  assert.ok(!isExecutable(join(routes, 'plain.txt'), undefined, true));
  assert.deepEqual(interpreter('/usr/bin/env node', 'p'), [process.execPath, 'p']);
  assert.deepEqual(interpreter('/usr/bin/env -S python3 -u', 'p'), ['python3', '-u', 'p']);
  assert.deepEqual(interpreter('/bin/sh', 'p'), ['sh', 'p']);
});
