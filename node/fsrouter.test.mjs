/** What the shared suite does not cover: `node --test node/fsrouter.test.mjs` from the repository root. */
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import {
  hostAllowed,
  interpreter,
  isExecutable,
  parseHosts,
  parseListen,
  parseStreamAfter,
  rangeOf,
  segmentsOf,
  serve,
} from './fsrouter.mjs';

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
const node = (name, code) => file(`routes/${name}`, `#!/usr/bin/env node\n${code}\n`, 0o755);
node('steps', "console.log('one'); setTimeout(() => console.log('two'), 1200);");
node('stops', "console.log('one'); setTimeout(() => process.exit(3), 700);");
node('hangs', "console.log('one'); setInterval(() => {}, 1000);");
node('fails', "console.error('no'); setTimeout(() => process.exit(2), 700);");
node('large', "process.stdout.write('x'.repeat(3_000_000));");
node('leaves', "console.log('one'); setTimeout(() => { console.log('x'.repeat(200_000)); require('fs').writeFileSync('left', 'done'); }, 700);");
if (process.platform !== 'win32') symlinkSync(routes, join(routes, 'sub', 'loop'));

const server = await serve({ routeDir: routes, listen: '127.0.0.1:0', timeoutSeconds: 1 });
const options = { routeDir: routes, listen: '127.0.0.1:0', log: () => {} };
const local = await serve({ ...options, allowedHosts: '127.0.0.1, LocalHost:7' });
const streaming = await serve({ ...options, timeoutSeconds: 3, streamAfter: 0.2 });
test.after(async () => {
  await Promise.all([server.close(), local.close(), streaming.close()]);
  rmSync(dir, { recursive: true });
});

/** Sends the path as it is; fetch would tidy it first. */
const ask = (path, { method = 'GET', headers = {}, body, port = server.port } = {}) =>
  new Promise((resolve, reject) => {
    const sent = request({ host: '127.0.0.1', port, path, method, headers, agent: false }, async (response) => {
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

test('answers only for the hosts it is given, files and listings included', async () => {
  const status = async (path, Host, method) => (await ask(path, { method, port: local.port, headers: { Host } })).status;
  for (const path of ['/plain.txt', '/sub', '/echo', '/missing']) assert.equal(await status(path, 'example.com'), 421, path);
  assert.equal(await status('/plain.txt', `127.0.0.1:${local.port}`), 200);
  assert.equal(await status('/plain.txt', 'localhost:7'), 200);
  assert.equal(await status('/plain.txt', 'localhost:8'), 421);
  assert.equal(await status('/plain.txt', '127.0.0.1.example.com'), 421);
  assert.equal(await status('/plain.txt', 'example.com', 'HEAD'), 421);
  const { text } = await ask('/plain.txt', { port: local.port, headers: { Host: 'example.com' } });
  assert.deepEqual(JSON.parse(text), { error: 'misdirected_request' });
  // Off unless set.
  assert.equal((await ask('/plain.txt', { headers: { Host: 'example.com' } })).status, 200);
  assert.ok(!hostAllowed(parseHosts('localhost'), undefined));
  assert.ok(hostAllowed(parseHosts('[::1]'), '[::1]:80'));
  assert.throws(() => parseHosts(' , '));
});

/** What arrived, when the first of it did, and whether the answer ended properly. */
async function watch(path) {
  const started = performance.now();
  const response = await fetch(`http://127.0.0.1:${streaming.port}${path}`);
  let [first, text, complete] = [null, '', true];
  try {
    for await (const chunk of response.body) {
      first ??= performance.now() - started;
      text += Buffer.from(chunk).toString();
    }
  } catch {
    complete = false;
  }
  return { status: response.status, first, text, complete, total: performance.now() - started };
}

test('streams a long handler, and ends the connection when it fails later', async () => {
  const steps = await watch('/steps');
  assert.deepEqual([steps.status, steps.text, steps.complete], [200, 'one\ntwo\n', true]);
  assert.ok(steps.total - steps.first > 500, 'the first line came well before the last');
  for (const path of ['/stops', '/hangs']) {
    const { status, text, complete } = await watch(path);
    assert.deepEqual([status, text, complete], [200, 'one\n', false], path);
  }
  // Nothing on stdout yet: the exit code still decides the status.
  const fails = await watch('/fails');
  assert.deepEqual([fails.status, fails.text], [500, 'no\n']);
  assert.equal((await watch('/large')).text.length, 3_000_000);
  assert.deepEqual([parseStreamAfter(undefined), parseStreamAfter('0')], [null, 0]);
  for (const wrong of ['soon', '-1', 'NaN']) assert.throws(() => parseStreamAfter(wrong));
});

test('a handler runs to its end when the reader of its stream leaves', async () => {
  const leaving = new AbortController();
  const response = await fetch(`http://127.0.0.1:${streaming.port}/leaves`, { signal: leaving.signal });
  await response.body.getReader().read();
  leaving.abort();
  await new Promise((done) => setTimeout(done, 1500));
  assert.equal(readFileSync(join(routes, 'left'), 'utf8'), 'done');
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
