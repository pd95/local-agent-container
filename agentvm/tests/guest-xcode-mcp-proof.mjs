import assert from 'node:assert/strict';
import { access, readFile, writeFile } from 'node:fs/promises';
import { request } from 'node:http';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

const [, , socketPath, evidence, fixture, project, marker] = process.argv;
const targetName = 'GuestXcodeMCPTests';
const route = '/mcp/guest-xcode';

function send(method, session, body) {
  return new Promise((resolve, reject) => {
    const headers = { accept: method === 'GET' ? 'text/event-stream' : 'application/json' };
    if (session) headers['mcp-session-id'] = session;
    const payload = body === undefined ? undefined : JSON.stringify(body);
    if (payload) {
      headers['content-type'] = 'application/json';
      headers['content-length'] = Buffer.byteLength(payload);
    }
    const req = request({ socketPath, path: route, method, headers, signal: AbortSignal.timeout(120_000) }, resolve);
    req.on('error', reject);
    req.end(payload);
  });
}

async function read(response) {
  let text = '';
  response.setEncoding('utf8');
  for await (const chunk of response) text += chunk;
  return text;
}

class Client {
  session;
  nextID = 0;

  async rpc(method, params, notification = false) {
    const id = ++this.nextID;
    const message = { jsonrpc: '2.0', method, params };
    if (!notification) message.id = id;
    const response = await send('POST', this.session, message);
    const body = await read(response);
    this.session ??= response.headers['mcp-session-id'];
    if (notification) {
      assert.equal(response.statusCode, 202, body);
      return;
    }
    assert.equal(response.statusCode, 200, body);
    const reply = JSON.parse(body);
    assert.equal(reply.id, id);
    if (reply.error) throw new Error(reply.error.message);
    return reply.result;
  }

  async initialize() {
    const reply = await this.rpc('initialize', {
      protocolVersion: '2025-03-26',
      capabilities: {},
      clientInfo: { name: 'agentvm-guest-xcode-proof', version: '1' },
    });
    assert.ok(reply?.capabilities?.tools && this.session, 'Expected an Xcode MCP tool session.');
    await this.rpc('notifications/initialized', {}, true);
    return (await this.rpc('tools/list', {})).tools;
  }

  async tool(name, args, allowError = false) {
    const result = await this.rpc('tools/call', { name, arguments: args });
    const text = result.content?.map(item => item.text).filter(Boolean).join('\n') ?? '';
    if (result.isError && !allowError) throw new Error(`${name}: ${text}`);
    if (result.structuredContent) return result.structuredContent;
    try {
      return JSON.parse(text);
    } catch {
      return { message: text };
    }
  }

  async stream() {
    const response = await send('GET', this.session);
    assert.equal(response.statusCode, 200);
    const iterator = response[Symbol.asyncIterator]();
    const greeting = await iterator.next();
    assert.match(String(greeting.value), /^: connected/);
    return async () => {
      while (!(await iterator.next()).done) {
        // Drain notifications until the relay closes the stream.
      }
    };
  }

  async close() {
    const response = await send('DELETE', this.session);
    assert.equal(response.statusCode, 204, await read(response));
  }

  async requireExpired() {
    const response = await send('POST', this.session, { jsonrpc: '2.0', id: 1, method: 'tools/list' });
    assert.equal(response.statusCode, 404, await read(response));
  }
}

function save(name, value) {
  return writeFile(join(evidence, name), JSON.stringify(value, null, 2) + '\n');
}

async function waitFor(name, milliseconds) {
  const deadline = Date.now() + milliseconds;
  do {
    try {
      await access(join(evidence, name));
      return;
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
    await delay(250);
  } while (Date.now() < deadline);
  throw new Error(`Timed out waiting for ${name}.`);
}

async function openWorkspace(client, tools, phase) {
  const schema = tools.find(tool => tool.name === 'XcodeOpenWorkspace')?.inputSchema;
  assert.equal(schema?.properties?.path?.type, 'string', 'Expected the headless XcodeOpenWorkspace path.');
  const deadline = Date.now() + 150_000;
  let prompted = false;
  let opened;
  for (;;) {
    try {
      opened = await client.tool('XcodeOpenWorkspace', { path: project });
      break;
    } catch (error) {
      if (!/waiting for the user to approve/i.test(error.message) || Date.now() >= deadline) throw error;
      if (!prompted) await save(`${phase}-approval.json`, { workspaceApprovalPending: true });
      prompted = true;
      await delay(3_000);
    }
  }
  assert.ok(opened.workspaceIdentifier, 'The guest Xcode did not identify the fixture workspace.');
  assert.equal(opened.workspacePath, project);
  assert.equal(opened.activeScheme, targetName);
  assert.equal(opened.activeRunDestination, 'My Mac');
  await save(`${phase}-open.json`, { workspaceApprovalPending: prompted });
  await waitFor(`${phase}-headless`, 90_000);
  return { workspaceIdentifier: opened.workspaceIdentifier };
}

async function verifyBuildAndTest(client, workspace, cleanSource) {
  const broken = await client.tool('BuildProject', { ...workspace, buildForTesting: true }, true);
  await save('diagnostic.json', broken);
  assert.ok(broken.errors?.some(issue => issue.classification === 'error' && issue.message?.includes(marker)),
    'The guest build did not report the deliberate compiler error.');

  await writeFile(join(fixture, `${targetName}.swift`), cleanSource);
  const built = await client.tool('BuildProject', { ...workspace, buildForTesting: true });
  await save('build.json', built);
  assert.match(built.buildResult, /^build (succeeded|successful)|^the project built successfully/i);
  assert.equal(built.errors?.some(issue => issue.classification === 'error'), false);

  const listed = await client.tool('GetTestList', workspace);
  const selected = listed.tests?.find(test =>
    test.targetName === targetName && test.isEnabled && /(?:^|\/)testGuestBuild(?:\(\))?$/.test(test.identifier));
  assert.ok(selected, 'The guest did not list the named native test.');
  const tested = await client.tool('RunSomeTests', {
    ...workspace,
    tests: [{ targetName, testIdentifier: selected.identifier }],
  });
  await save('test-result.json', tested);
  assert.equal(tested.counts?.passed, 1);
  assert.equal(tested.counts?.failed, 0);
  assert.equal(tested.counts?.notRun, 0);
  assert.equal(tested.results?.length, 1);
  assert.equal(tested.results[0].identifier, selected.identifier);
  assert.equal(tested.results[0].targetName, targetName);
}

const sourcePath = join(fixture, `${targetName}.swift`);
const clean = await readFile(sourcePath, 'utf8');
await writeFile(sourcePath, `${clean}\n#error("${marker}")\n`);

const first = new Client();
const firstTools = await first.initialize();
const workspace = await openWorkspace(first, firstTools, 'first');
await verifyBuildAndTest(first, workspace, clean);
await first.tool('XcodeCloseWorkspace', workspace);
const closed = await first.stream();
await first.close();
await closed();
await first.requireExpired();

const stopping = new Client();
await stopping.initialize();
const stopped = await stopping.stream();
await save('ready-to-stop.json', true);
await stopped();
await stopping.requireExpired();
await save('stream-ended.json', true);

await waitFor('restart-ready', 175_000);
await stopping.requireExpired();
const restarted = new Client();
const restartedTools = await restarted.initialize();
assert.notEqual(restarted.session, stopping.session);
const reopened = await openWorkspace(restarted, restartedTools, 'restarted');
await restarted.tool('XcodeCloseWorkspace', reopened);
await restarted.close();
