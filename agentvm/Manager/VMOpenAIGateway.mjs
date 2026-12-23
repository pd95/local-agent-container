import http from 'node:http';
import net from 'node:net';
import { timingSafeEqual } from 'node:crypto';
import { readFileSync } from 'node:fs';

const [web, backend, catalogFile] = process.argv.slice(2);
const [major, minor] = process.versions.node.split('.').map(Number);
if (major < 18 || (major === 18 && minor < 3)) process.exit(1);
const capability = await new Promise((resolve, reject) => {
  let input = '';
  function read(chunk) {
    input += chunk.toString('ascii');
    if (input.length > 37) reject(new Error('Invalid route grant'));
    if (input.endsWith('\n')) {
      process.stdin.removeListener('data', read);
      resolve(input.slice(0, -1));
    }
  }
  process.stdin.on('data', read);
  process.stdin.once('end', () => reject(new Error('Missing route grant')));
});
if (!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(capability)) process.exit(1);
const authorization = Buffer.from(`Bearer ${capability}`);
const catalog = readFileSync(catalogFile);
const requestLimit = 8 * 1024 * 1024;

function authorized(req) {
  const values = req.headersDistinct.authorization;
  if (values?.length !== 1) return false;
  const value = Buffer.from(values[0]);
  return value.length === authorization.length && timingSafeEqual(value, authorization);
}

function fail(res, status, error) {
  res.writeHead(status, { 'Content-Type': 'application/json' }).end(JSON.stringify({ error }));
}

async function respond(body, res) {
  const length = Buffer.alloc(4);
  length.writeUInt32BE(body.length);
  const peer = net.createConnection(backend);
  res.once('close', () => peer.destroy());
  peer.write(length);
  peer.write(body);
  let status;
  let prelude = Buffer.alloc(0);
  try {
    for await (let chunk of peer) {
      if (status === undefined) {
        prelude = Buffer.concat([prelude, chunk]);
        if (prelude.length < 2) continue;
        const count = prelude.readUInt16BE();
        if (count < 1 || count > 2048) throw new Error('Invalid response header');
        if (prelude.length < count + 2) continue;
        const header = JSON.parse(prelude.subarray(2, count + 2));
        if (header.requestID) res.setHeader('X-Request-ID', header.requestID);
        status = header.status;
        if (status !== 200) {
          const diagnostic = [header.code, header.requestID].filter(Boolean).join(', ');
          const details = diagnostic ? ` (${diagnostic})` : '';
          fail(res, status, {
            message: `Mac ChatGPT request failed (HTTP ${status})${details}.`, code: header.code, param: header.param,
          });
          return;
        }
        res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
        res.flushHeaders();
        chunk = prelude.subarray(count + 2);
        prelude = Buffer.alloc(0);
      }
      if (chunk.length) {
        await new Promise((resolve, reject) => res.write(chunk, error => error ? reject(error) : resolve()));
      }
    }
    if (status === undefined) throw new Error('The Mac ended the request before returning a status');
    res.end();
  } finally {
    peer.destroy();
  }
}

process.umask(0o077);
const server = http.createServer({ requestTimeout: 15_000, headersTimeout: 10_000 }, async (req, res) => {
  res.setHeader('Connection', 'close');
  if (!authorized(req)) return fail(res, 403, { message: 'The Codex invocation is not authorized.' });
  if (req.method === 'GET' && req.url === '/v1/models') {
    return res.writeHead(200, { 'Content-Type': 'application/json' }).end(catalog);
  }
  if (req.method !== 'POST' || req.url !== '/v1/responses') return res.writeHead(404).end();
  if (!/^application\/json(?:\s*;|$)/i.test(req.headers['content-type'] ?? '')) return res.writeHead(415).end();
  try {
    const chunks = [];
    let size = 0;
    for await (const chunk of req.iterator({ destroyOnReturn: false })) {
      size += chunk.length;
      if (size > requestLimit) return res.writeHead(413).end();
      chunks.push(chunk);
    }
    if (!size) return res.writeHead(400).end();
    await respond(Buffer.concat(chunks, size), res);
  } catch {
    if (res.headersSent) res.destroy();
    else if (!res.destroyed) fail(res, 502, { message: 'The Mac ChatGPT route is unavailable.' });
  }
});
server.maxConnections = 4;
server.maxRequestsPerSocket = 1;

function stop() {
  server.close();
  server.closeAllConnections();
}
process.once('SIGTERM', stop);
process.stdin.once('end', stop);
process.stdin.resume();
if (!process.stdin.readableEnded) server.listen(web);
