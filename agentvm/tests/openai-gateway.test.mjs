import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm, stat, writeFile } from 'node:fs/promises';
import http from 'node:http';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

test('the gateway authorizes one route and relays the complete SSE response', { timeout: 5000 }, async () => {
  const workspace = await mkdtemp(join(tmpdir(), 'agentvm-route-test.'));
  const web = join(workspace, 'web');
  const api = join(workspace, 'api');
  const catalogFile = join(workspace, 'models.json');
  const catalog = { models: [{ slug: 'fixture-model', shell_type: 'shell_command' }] };
  await writeFile(catalogFile, JSON.stringify(catalog));
  const frames = 'event: response.output_text.delta\ndata: {"delta":"ok"}\n\n' +
    'event: response.completed\ndata: {"type":"response.completed"}\n\n';
  const requests = [];
  let requestEnded;
  const heldRequestClosed = new Promise(resolve => { requestEnded = resolve; });
  const backend = net.createServer(socket => {
    let message = Buffer.alloc(0);
    socket.on('data', bytes => {
      message = Buffer.concat([message, bytes]);
      if (message.length < 4 || message.length < 4 + message.readUInt32BE()) return;
      const request = JSON.parse(message.subarray(4));
      requests.push(request);
      const header = Buffer.from(JSON.stringify({ status: 200, requestID: 'req_synthetic' }));
      const size = Buffer.alloc(2);
      size.writeUInt16BE(header.length);
      socket.write(Buffer.concat([size, header, Buffer.from(frames.slice(0, 25))]));
      if (request.hold) socket.once('close', requestEnded);
      else socket.end(frames.slice(25));
    });
  });
  const gatewayScript = fileURLToPath(new URL('../Manager/VMOpenAIGateway.mjs', import.meta.url));
  backend.listen(api);
  await once(backend, 'listening');
  const capability = '45ED6852-FFA2-4419-8D4E-B97845F56B64';
  const gateway = spawn(process.execPath, [gatewayScript, web, api, catalogFile]);
  const exited = once(gateway, 'exit');
  gateway.stdin.write(capability + '\n');
  try {
    for (let attempt = 0; attempt < 100; attempt++) {
      if ((await stat(web).catch(() => null))?.isSocket()) break;
      await delay(20);
    }
    async function request(method, path, token, body) {
      return new Promise((resolve, reject) => {
        const headers = { 'Content-Type': 'application/json' };
        if (token) headers.Authorization = `Bearer ${token}`;
        const req = http.request({ socketPath: web, method, path, headers }, async res => {
          const chunks = [];
          try {
            for await (const chunk of res) chunks.push(chunk);
            resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks).toString() });
          } catch (error) { reject(error); }
        });
        req.on('error', reject);
        req.end(body);
      });
    }
    assert.equal((await request('POST', '/v1/responses', 'wrong', '{}')).status, 403);
    assert.equal((await request('GET', '/v1/models', 'wrong')).status, 403);
    const models = await request('GET', '/v1/models', capability);
    assert.equal(models.status, 200);
    assert.deepEqual(JSON.parse(models.body), catalog);
    assert.equal((await request('POST', '/v1/chat/completions', capability, '{}')).status, 404);
    assert.equal(requests.length, 0);
    const response = await request('POST', '/v1/responses', capability, '{"model":"fixture-model"}');
    assert.equal(response.status, 200);
    assert.equal(response.headers['x-request-id'], 'req_synthetic');
    assert.equal(response.body, frames);
    assert.deepEqual(requests, [{ model: 'fixture-model' }]);
    await new Promise((resolve, reject) => {
      const req = http.request({
        socketPath: web, method: 'POST', path: '/v1/responses',
        headers: { Authorization: `Bearer ${capability}`, 'Content-Type': 'application/json' },
      }, res => {
        res.once('data', () => {
          res.destroy();
          resolve();
        });
      });
      req.on('error', reject);
      req.end('{"model":"fixture-model","hold":true}');
    });
    await heldRequestClosed;
  } finally {
    gateway.stdin.end();
    await exited;
    backend.close();
    await rm(workspace, { recursive: true, force: true });
  }
});
