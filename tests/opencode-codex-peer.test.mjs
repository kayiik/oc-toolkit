import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, readdir, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';
import { createHash } from 'node:crypto';
import { callPeer } from '../adapters/opencode/peer-send.mjs';
import { createLocalProxy } from '../adapters/codex/local-proxy.mjs';
import { callPeerTool } from '../adapters/opencode/peer-message-client.mjs';

const sourceId = 'ses_fixtureopencode0001';
const threadId = '11111111-1111-4111-8111-111111111111';
const request = () => ({ target: 'reviewer', messageId: 'message-peer-test-001', correlationId: 'correlation-peer-test-001', kind: 'ask', body: 'Confirm this fixture message.' });
const profile = root => ({ schemaVersion: 1, enabled: true, workspace: root, sourceSessionIds: [sourceId], stateDirectory: path.join(root, 'receipts'), codexPath: process.execPath, recipient: { alias: 'reviewer', harness: 'codex', threadId, workspace: root } });
const origin = root => ({ sessionId: sourceId, directory: root });
async function fixture(run) { const root = await mkdtemp(path.join(tmpdir(), 'coord-peer-')); try { return await run(root); } finally { await rm(root, { recursive: true, force: true }); } }

function transport(root, options = {}) {
  const state = { opened: 0, added: 0, reads: 0, listed: 0, closed: 0, permissions: 0, entries: [], methods: [] };
  const connect = async () => {
    state.opened++;
    return {
      readThread: async id => { state.reads++; state.methods.push('thread/read'); assert.equal(id, threadId); return { thread: { id: options.wrongId ? 'wrong' : threadId, cwd: options.wrongWorkspace ? path.dirname(root) : root, status: options.status ?? { type: 'idle' } } }; },
      addQueue: async args => {
        state.added++; state.methods.push('thread/queue/add'); assert.equal(args.threadId, threadId); assert.equal(Object.hasOwn(args, 'model'), false); assert.equal(Object.hasOwn(args, 'approvalPolicy'), false);
        await options.onAdd?.();
        const entry = { id: `queue-fixture-${state.added}`, ...args, input: args.input.map(({ text_elements, ...part }) => part) };
        if (options.record !== false) state.entries.push(entry);
        if (options.fail) throw new Error('Synthetic acknowledgement loss.');
        return { queuedSubmission: entry };
      },
      listQueue: async args => { state.listed++; state.methods.push('thread/queue/list'); assert.equal(args.threadId, threadId); return { data: state.entries }; },
      close: () => { state.closed++; },
    };
  };
  const permission = async value => { state.permissions++; assert.equal(value.permission, 'peer-message_send_message'); assert.deepEqual(value.patterns, [`reviewer:${threadId}`]); };
  return { state, connect, permission };
}
function invoke(root, t, extra = {}) { return callPeer({ operation: 'send_message', args: request(), origin: origin(root), profile: profile(root), requestPermission: t.permission, ...extra }, t); }

test('normal native source queues a correlated message only to the verified loaded recipient', () => fixture(async root => {
  const t = transport(root); const result = await invoke(root, t);
  assert.equal(result.state, 'accepted'); assert.equal(result.nativeQueueId, 'queue-fixture-1');
  assert.equal(t.state.permissions, 1); assert.deepEqual(t.state.methods, ['thread/read', 'thread/queue/add']);
  const text = t.state.entries[0].input[0].text;
  assert.match(text, new RegExp(`from=opencode:${sourceId}`)); assert.match(text, /correlation_id=correlation-peer-test-001/);
  assert.equal(t.state.closed, 1);
}));

test('source, alias and profile validation refuse before opening a proxy', () => fixture(async root => {
  const t = transport(root);
  for (const extra of [{ profile: { ...profile(root), enabled: false } }, { origin: { ...origin(root), sessionId: 'ses_notenrolled0001' } }, { origin: { ...origin(root), directory: path.dirname(root) } }, { profile: { ...profile(root), sourceSessionIds: sourceId } }, { args: { ...request(), target: 'unapproved' } }, { args: { ...request(), sessionId: sourceId } }]) await assert.rejects(invoke(root, t, extra));
  assert.equal(t.state.opened, 0); assert.equal(t.state.added, 0);
}));

test('wrong actual metadata, unloaded sessions and approval/input waits refuse without submission', () => fixture(async root => {
  for (const options of [{ wrongId: true }, { wrongWorkspace: true }, { status: { type: 'notLoaded' } }, { status: { type: 'systemError' } }, { status: { type: 'active', activeFlags: ['waitingOnApproval'] } }, { status: { type: 'active', activeFlags: ['waitingOnUserInput'] } }]) {
    const t = transport(root, options); await assert.rejects(invoke(root, t)); assert.equal(t.state.added, 0); assert.equal(t.state.permissions, 0);
  }
}));

test('busy native queue uses admission rather than steer or interruption', () => fixture(async root => {
  const t = transport(root, { status: { type: 'active', activeFlags: [] } });
  assert.equal((await invoke(root, t)).state, 'accepted'); assert.deepEqual(t.state.methods, ['thread/read', 'thread/queue/add']);
}));

test('durable admission survives consumed queue entries and rejects changed content or mapping', () => fixture(async root => {
  const t = transport(root); await invoke(root, t); t.state.entries = [];
  const replay = await invoke(root, t); assert.equal(replay.state, 'accepted'); assert.equal(replay.repeated, true); assert.equal(t.state.added, 1); assert.equal(t.state.opened, 1);
  await assert.rejects(invoke(root, t, { args: { ...request(), body: 'Different content.' } }), /different content/);
  await assert.rejects(invoke(root, t, { profile: { ...profile(root), recipient: { ...profile(root).recipient, workspace: path.dirname(root) } } }), /another recipient/);
  assert.equal(t.state.added, 1);
}));

test('lost acknowledgement reconciles one admission; absent evidence never causes a resend', () => fixture(async root => {
  const accepted = transport(root, { fail: true }); assert.equal((await invoke(root, accepted)).state, 'accepted-reconciled'); assert.equal(accepted.state.added, 1);
  const uncertain = transport(root, { fail: true, record: false }); const args = { ...request(), messageId: 'message-peer-unknown' };
  assert.equal((await invoke(root, uncertain, { args })).state, 'unknown');
  assert.equal((await invoke(root, uncertain, { args })).state, 'unknown'); assert.equal(uncertain.state.added, 1);
}));

test('native denial and cancellation do not enqueue or grant permission', () => fixture(async root => {
  const t = transport(root);
  await assert.rejects(invoke(root, t, { requestPermission: async () => { throw new Error('Native permission denied.'); } }), /permission denied/);
  const controller = new AbortController();
  await assert.rejects(invoke(root, t, { abort: controller.signal, requestPermission: async () => controller.abort() }), /cancelled/);
  assert.equal(t.state.added, 0); assert.equal((await readdir(profile(root).stateDirectory)).length, 0);
}));

test('concurrent duplicate cannot acquire the same message lock', () => fixture(async root => {
  let entered; const admitted = new Promise(resolve => { entered = resolve; });
  let release; const held = new Promise(resolve => { release = resolve; });
  const t = transport(root, { onAdd: async () => { entered(); await held; } });
  const first = invoke(root, t); await admitted; await assert.rejects(invoke(root, t), /locked/); release();
  assert.equal((await first).state, 'accepted'); assert.equal(t.state.added, 1);
}));

test('own-status lookup cannot expose another enrolled source receipt', () => fixture(async root => {
  const t = transport(root); await invoke(root, t);
  const other = 'ses_fixtureopencode0002'; const p = { ...profile(root), sourceSessionIds: [sourceId, other] };
  const status = await callPeer({ operation: 'get_message_status', args: { messageId: request().messageId }, origin: { sessionId: other, directory: root }, profile: p }, t);
  assert.equal(status.state, 'not-found'); assert.equal(t.state.added, 1);
  const own = await callPeer({ operation: 'get_message_status', args: { messageId: request().messageId }, origin: origin(root), profile: p }, t); assert.equal(own.state, 'accepted');
}));

test('installed native-context client forwards host identity and permission handler in process', () => fixture(async root => {
  const adapter = path.join(root, 'adapter.mjs'); const configPath = path.join(root, 'profile.json'); const registration = path.join(root, 'registration.json');
  await writeFile(adapter, `export async function callPeer(value) { await value.requestPermission({permission:'fixture'}); return {origin:value.origin,operation:value.operation}; }`);
  await writeFile(configPath, '{}'); await writeFile(registration, JSON.stringify({ schemaVersion: 1, adapterPath: adapter, configPath }));
  let asked = 0; const context = { sessionID: sourceId, directory: root, ask: async () => { asked++; } };
  const result = await callPeerTool({ operation: 'send_message', args: request(), context, registrationURL: registration });
  assert.equal(result.origin.sessionId, sourceId); assert.equal(result.origin.directory, root); assert.equal(asked, 1);
  await assert.rejects(callPeerTool({ operation: 'send_message', args: request(), context: { ...context, sessionID: 'not-native' }, registrationURL: registration }), /native/);
}));

function websocketFixture(root, options = {}) {
  const state = { calls: [], spawns: 0, killed: 0, pongs: 0, errors: [] };
  function serverFrame(opcode, body, fin = true) {
    body = Buffer.isBuffer(body) ? body : Buffer.from(body);
    const extra = body.length < 126 ? 0 : body.length <= 65535 ? 2 : 8;
    const header = Buffer.alloc(2 + extra); header[0] = (fin ? 128 : 0) | opcode; header[1] = extra === 0 ? body.length : extra === 2 ? 126 : 127;
    if (extra === 2) header.writeUInt16BE(body.length, 2); if (extra === 8) header.writeBigUInt64BE(BigInt(body.length), 2);
    return Buffer.concat([header, body]);
  }
  const spawnProcess = (exe, argv, configuration) => {
    state.spawns++; assert.equal(exe, process.execPath); assert.deepEqual(argv, ['app-server', 'proxy']); assert.equal(configuration.env.OPENAI_API_KEY, undefined);
    const child = new EventEmitter(); child.stdout = new PassThrough(); child.stderr = new PassThrough(); let input = Buffer.alloc(0), upgraded = false;
    child.kill = () => { state.killed++; queueMicrotask(() => { child.stdout.end(); child.stderr.end(); child.emit('close', 0); }); return true; };
    function answer(request) {
      state.calls.push(request); if (request.id === undefined) return;
      let result;
      if (request.method === 'initialize') result = { userAgent: 'websocket-fixture' };
      else if (request.method === 'thread/read') result = { thread: { id: request.params.threadId, cwd: root, status: { type: 'idle' } }, ...(options.large ? { padding: 'x'.repeat(70000) } : {}) };
      else if (request.method === 'thread/queue/add') result = { queuedSubmission: { id: 'queue-protocol-fixture', ...request.params } };
      else if (request.method === 'thread/queue/list') result = { data: [] };
      else throw new Error('Unexpected native method.');
      const payload = Buffer.from(JSON.stringify({ jsonrpc: '2.0', id: request.id, result }));
      if (request.method === 'thread/read' && options.invalidFrame) { child.stdout.write(Buffer.from([0x81, 0x80])); return; }
      if (request.method === 'thread/read' && options.tooLarge) { const header = Buffer.alloc(10); header[0] = 0x81; header[1] = 127; header.writeBigUInt64BE(1048577n, 2); child.stdout.write(header); return; }
      if (request.method === 'thread/read' && options.fragment) {
        const split = Math.floor(payload.length / 2); child.stdout.write(serverFrame(1, payload.subarray(0, split), false)); child.stdout.write(serverFrame(9, 'ping')); child.stdout.write(serverFrame(0, payload.subarray(split)));
      } else { const encoded = serverFrame(1, payload); child.stdout.write(encoded.subarray(0, 1)); child.stdout.write(encoded.subarray(1)); }
    }
    child.stdin = new Writable({ write(chunk, _encoding, callback) {
      try {
        input = Buffer.concat([input, chunk]);
        if (!upgraded) {
          const end = input.indexOf('\r\n\r\n'); if (end < 0) { callback(); return; }
          const request = input.subarray(0, end).toString('ascii'); assert.match(request, /^GET \/ HTTP\/1.1/); assert.match(request, /Upgrade: websocket/);
          const key = /Sec-WebSocket-Key: ([^\r]+)/.exec(request)[1]; const accept = createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
          input = input.subarray(end + 4); upgraded = true;
          if (!options.stall) {
            const response = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + (options.badAccept ? 'wrong' : accept) + '\r\n\r\n';
            child.stdout.write(response.slice(0, 17)); child.stdout.write(response.slice(17));
          }
        }
        while (input.length >= 2) {
          assert.equal(input[0] & 128, 128); assert.equal(input[1] & 128, 128, 'client frames must be masked');
          const opcode = input[0] & 15; let length = input[1] & 127, offset = 2;
          if (length === 126) { if (input.length < 4) break; length = input.readUInt16BE(2); offset = 4; }
          if (length === 127) { if (input.length < 10) break; length = Number(input.readBigUInt64BE(2)); offset = 10; }
          if (input.length < offset + 4 + length) break;
          const mask = input.subarray(offset, offset + 4), payload = Buffer.from(input.subarray(offset + 4, offset + 4 + length)); input = input.subarray(offset + 4 + length);
          for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
          if (opcode === 10) { assert.equal(payload.toString(), 'ping'); state.pongs++; } else { assert.equal(opcode, 1); answer(JSON.parse(payload.toString('utf8'))); }
        }
        callback();
      } catch (error) { state.errors.push(error.message); callback(error); }
    } });
    return child;
  };
  return { state, spawnProcess };
}

test('native proxy performs HTTP Upgrade and masked WebSocket JSON-RPC, retaining only the supported methods', () => fixture(async root => {
  const wire = websocketFixture(root); const client = await createLocalProxy({ codexPath: process.execPath, workspace: root, spawnProcess: wire.spawnProcess });
  try {
    assert.equal((await client.readThread(threadId)).thread.cwd, root);
    const admitted = await client.addQueue({ threadId, clientUserMessageId: 'client-fixture-id', input: [{ type: 'text', text: 'fixture' }] }); assert.equal(admitted.queuedSubmission.id, 'queue-protocol-fixture');
    assert.deepEqual((await client.listQueue({ threadId })).data, []);
    assert.deepEqual(wire.state.calls.map(c => c.method), ['initialize', 'initialized', 'thread/read', 'thread/queue/add', 'thread/queue/list']); assert.equal(wire.state.calls[2].params.includeTurns, false);
  } finally { await client.close(); }
  assert.equal(wire.state.spawns, 1); assert.equal(wire.state.killed, 1); assert.deepEqual(wire.state.errors, []);
}));

test('proxy handles fragmented responses and ping/pong without another RPC or reconnect', () => fixture(async root => {
  const wire = websocketFixture(root, { fragment: true }); const client = await createLocalProxy({ codexPath: process.execPath, workspace: root, spawnProcess: wire.spawnProcess });
  try { assert.equal((await client.readThread(threadId)).thread.id, threadId); assert.equal(wire.state.pongs, 1); assert.equal(wire.state.spawns, 1); } finally { await client.close(); }
  assert.deepEqual(wire.state.errors, []);
}));

test('proxy validates 64-bit frame lengths in both directions within the existing bound', () => fixture(async root => {
  const wire = websocketFixture(root, { large: true }); const client = await createLocalProxy({ codexPath: process.execPath, workspace: root, spawnProcess: wire.spawnProcess });
  try { assert.equal((await client.readThread(threadId)).padding.length, 70000); const body = 'x'.repeat(70000); assert.equal((await client.addQueue({ threadId, input: [{ type: 'text', text: body }] })).queuedSubmission.input[0].text, body); } finally { await client.close(); }
  assert.deepEqual(wire.state.errors, []);
}));

test('wrong handshake acceptance and stalled upgrades fail closed and reap only their own proxy', () => fixture(async root => {
  for (const options of [{ badAccept: true }, { stall: true }]) { const wire = websocketFixture(root, options); await assert.rejects(createLocalProxy({ codexPath: process.execPath, workspace: root, spawnProcess: wire.spawnProcess, timeoutMs: 30 }), /WebSocket/); assert.equal(wire.state.killed, 1); assert.equal(wire.state.calls.length, 0); assert.deepEqual(wire.state.errors, []); }
}));

test('masked server frames and over-bound declarations reject pending reads without queue calls', () => fixture(async root => {
  for (const options of [{ invalidFrame: true }, { tooLarge: true }]) { const wire = websocketFixture(root, options); const client = await createLocalProxy({ codexPath: process.execPath, workspace: root, spawnProcess: wire.spawnProcess }); try { await assert.rejects(client.readThread(threadId), /unavailable/); } finally { await client.close(); } assert.equal(wire.state.calls.some(v => v.method === 'thread/queue/add'), false); assert.equal(wire.state.spawns, 1); assert.deepEqual(wire.state.errors, []); }
}));
