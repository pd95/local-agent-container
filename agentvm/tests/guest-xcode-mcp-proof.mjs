import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { access, readFile, writeFile } from 'node:fs/promises';
import { request } from 'node:http';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

const [, , socketPath, evidence, fixture, project, marker] = process.argv;
const container = socketPath === '--container';
const policy = process.argv[7];
const targetName = 'GuestXcodeMCPTests';
const route = '/mcp/guest-xcode';
const proxy = { host: '127.0.0.1', port: 47123 };

function send(method, session, body) {
  return new Promise((resolve, reject) => {
    const headers = { accept: method === 'GET' ? 'text/event-stream' : 'application/json' };
    if (session) headers['mcp-session-id'] = session;
    const payload = body === undefined ? undefined : JSON.stringify(body);
    if (payload) {
      headers['content-type'] = 'application/json';
      headers['content-length'] = Buffer.byteLength(payload);
    }
    const transport = container ? proxy : { socketPath };
    const req = request({ ...transport, path: route, method, headers, signal: AbortSignal.timeout(120_000) }, resolve);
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
  if (!container && !policy) await waitFor(`${phase}-headless`, 90_000);
  return { workspaceIdentifier: opened.workspaceIdentifier };
}

async function verifyBuildAndTest(client, workspace, cleanSource) {
  const broken = await client.tool('BuildProject', { ...workspace, buildForTesting: true }, true);
  await save('diagnostic.json', broken);
  assert.ok(broken.errors?.some(issue => issue.classification === 'error' && issue.message?.includes(marker)),
    'The guest build did not report the deliberate compiler error.');

  const source = join(fixture, `${targetName}.swift`);
  await writeFile(source, cleanSource);
  if (container) {
    // Keep the same inode across both mounts and check the bytes before rebuilding.
    await save('source-corrected.json', true);
    await waitFor('guest-verified', 45_000);
  }
  const built = await client.tool('BuildProject', { ...workspace, buildForTesting: true }, true);
  await save('build.json', built);
  if (built.errors?.length) console.error('Guest build diagnostics:', JSON.stringify(built.errors, null, 2));
  assert.match(built.buildResult, /^build (succeeded|successful)|^the project built successfully/i);
  assert.equal(built.errors?.some(issue => issue.classification === 'error'), false);

  // A clean build can finish before Xcode refreshes the test plan's discovered tests.
  const deadline = Date.now() + 30_000;
  let listed;
  let selected;
  do {
    listed = await client.tool('GetTestList', workspace);
    selected = listed.tests?.find(test =>
      test.targetName === targetName && test.isEnabled && /(?:^|\/)testGuestBuild(?:\(\))?$/.test(test.identifier));
    if (selected || Date.now() >= deadline) break;
    await delay(1_000);
  } while (Date.now() < deadline);
  await save('test-list.json', listed);
  if (!selected) console.error('Guest test discovery:', JSON.stringify(listed).slice(0, 3000));
  assert.ok(selected, 'The guest did not list the named native test.');
  const tested = await client.tool('RunSomeTests', {
    ...workspace,
    tests: [{ targetName, testIdentifier: selected.identifier }],
  });
  await save('test-result.json', tested);
  if (tested.counts?.passed !== 1) console.error('Guest test results:', JSON.stringify(tested.results, null, 2));
  assert.equal(tested.counts?.passed, 1);
  assert.equal(tested.counts?.failed, 0);
  assert.equal(tested.counts?.notRun, 0);
  assert.equal(tested.results?.length, 1);
  assert.equal(tested.results[0].identifier, selected.identifier);
  assert.equal(tested.results[0].targetName, targetName);
}

async function verifyContainer() {
  const server = JSON.parse(execFileSync('codex', ['mcp', 'get', 'guest-xcode', '--json'], { encoding: 'utf8' }));
  assert.equal(server.enabled, true);
  assert.equal(server.transport.type, 'streamable_http');
  assert.equal(server.transport.url, `http://${proxy.host}:${proxy.port}${route}`);
  console.log('Codex registered guest-xcode through the container proxy.');
}

async function verifyProject() {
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
}

async function verifyRestart() {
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
}

async function verifyPolicy() {
  const client = new Client();
  const tools = await client.initialize();
  assert.ok(tools.some(tool => tool.name === 'XcodeOpenWorkspace'));
  try {
    if (policy === 'ordinary') {
      await assert.rejects(
        client.tool('XcodeOpenWorkspace', { path: project }), /waiting for the user to approve/i);
    } else {
      assert.equal(policy, 'all-agents');
      const opened = await client.tool('XcodeOpenWorkspace', { path: project });
      assert.equal(opened.workspacePath, project);
      assert.ok(opened.workspaceIdentifier);
      await client.tool('XcodeCloseWorkspace', { workspaceIdentifier: opened.workspaceIdentifier });
    }
    await save('policy.json', { policy });
  } finally {
    await client.close();
  }
}

if (policy) {
  await verifyPolicy();
} else {
  if (container) await verifyContainer();
  await verifyProject();
  if (container) {
    console.log('Guest diagnostic, clean build, named native test and session closure passed.');
  } else {
    await verifyRestart();
  }
}
