import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, readdir, readFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { createServer } from 'node:http';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { prepare, bindNativeEvent, dispatchBound, handleNativeEvent, toolName } from '../adapters/codex/hook-peer.mjs';

const sessionId = '11111111-1111-4111-8111-111111111111';
const otherId = '22222222-2222-4222-8222-222222222222';
const request = () => ({ target: 'reviewer', messageId: 'message-test-0001', correlationId: 'correlation-test-0001', kind: 'ask', body: 'Confirm the bounded test request.' });
const env = { COORD_FIXTURE_PASSWORD: 'fake-test-only' };
const profile = root => ({ schemaVersion: 1, enabled: true, workspace: root, sourceSessionIds: [sessionId], stateDirectory: path.join(root, 'receipts'), recipient: { alias: 'reviewer', harness: 'opencode', sessionId: 'ses_fixtureworker0002', workspace: root, endpoint: 'http://127.0.0.1:9', username: 'fixture', passwordEnv: 'COORD_FIXTURE_PASSWORD' } });
const event = (root, input = request()) => ({ hook_event_name: 'PostToolUse', tool_name: toolName, session_id: sessionId, cwd: root, turn_id: 'turn-test-0001', tool_use_id: 'call-test-0001', tool_input: input, tool_response: { structuredContent: prepare(input) } });

async function fixture(run) {
  const root = await mkdtemp(path.join(tmpdir(), 'coord-codex-hook-'));
  try { return await run(root); } finally { await rm(root, { recursive: true, force: true }); }
}

function fakeTransport(root, options = {}) {
  const state = { posts: 0, gets: 0, text: '', markers: [], inbox: [], accepted: false };
  const fetchImpl = async (url, init) => {
    state.gets++;
    assert.equal(new URL(url).searchParams.get('directory'), root);
    assert.equal(init.redirect, 'error');
    assert.equal(init.headers.Authorization, 'Basic ' + Buffer.from('fixture:fake-test-only').toString('base64'));
    assert.ok(new URL(url).pathname.startsWith('/api/session/'), 'v2 API prefix is required');
    if (init.method === 'POST') {
      assert.ok(new URL(url).pathname.endsWith('/prompt'));
      const body = JSON.parse(init.body);
      assert.deepEqual(Object.keys(body).sort(), ['delivery', 'resume', 'text']);
      assert.equal(body.resume, true); assert.equal(body.delivery, 'queue');
      state.posts++;
      state.text = body.text;
      await options.onPost?.();
      if (options.record !== false) {
        if (options.inboxOnly) state.inbox = [{ type: 'user', payload: { text: state.text } }];
        else state.markers = [{ type: 'user', text: state.text }];
      }
      if (options.fail) throw new Error('Synthetic transport interruption containing fake-test-only');
      state.accepted = true;
      return new Response(null, { status: 204 });
    }
    if (new URL(url).pathname.endsWith('/message')) return Response.json({ data: state.markers, cursor: {} });
    if (new URL(url).pathname.endsWith('/inbox')) return Response.json({ data: state.inbox });
    return Response.json({ data: { id: options.wrongTarget ? 'ses_wrongtarget0000' : 'ses_fixtureworker0002', location: { directory: root } } });
  };
  return { state, fetchImpl, env };
}

test('preparation has no source identity and makes no delivery claim', () => {
  const result = prepare(request());
  assert.equal(result.prepared, true); assert.equal(result.dispatched, false);
  assert.throws(() => prepare({ ...request(), sessionId }), /Source identity/);
  assert.throws(() => prepare({ ...request(), kind: 'answer' }), /replyTo/);
});

test('native callback requires enrolled session, exact workspace, successful matching result and supported event', () => fixture(async root => {
  const p = profile(root); const e = event(root);
  assert.equal(bindNativeEvent(e, p).source.sessionId, sessionId);
  for (const changed of [{ ...e, session_id: otherId }, { ...e, cwd: path.dirname(root) }, { ...e, turn_id: '' }, { ...e, tool_name: 'Bash' }, { ...e, hook_event_name: 'PreToolUse' }, { ...e, tool_response: { isError: true } }, { ...e, tool_input: { ...e.tool_input, body: 'Different body.' } }]) assert.throws(() => bindNativeEvent(changed, p));
  assert.throws(() => bindNativeEvent(e, { ...p, enabled: false }), /disabled/);
  assert.deepEqual(await handleNativeEvent({ ...e, hook_event_name: 'PermissionRequest' }, p), {});
}));

test('public endpoints and mismatched recipient aliases are refused before transport', () => fixture(async root => {
  const p = profile(root);
  assert.throws(() => bindNativeEvent(event(root), { ...p, recipient: { ...p.recipient, endpoint: 'https://example.com' } }), /loopback/);
  assert.throws(() => bindNativeEvent(event(root), { ...p, recipient: { ...p.recipient, alias: 'another-lane' } }), /enrolled/);
}));

test('accepted durable receipt prevents a repeat after history rolls over and rejects identity reuse', () => fixture(async root => {
  const p = profile(root); const e = event(root); const bound = bindNativeEvent(e, p); const transport = fakeTransport(root);
  const first = await dispatchBound(bound, transport); assert.equal(first.state, 'accepted');
  assert.match(transport.state.text, new RegExp(`from=codex:${sessionId}`));
  transport.state.markers = [];
  const second = await dispatchBound(bindNativeEvent({ ...e, turn_id: 'turn-test-0002' }, p), transport);
  assert.equal(second.repeated, true); assert.equal(second.state, 'accepted'); assert.equal(transport.state.posts, 1);
  const different = event(root, { ...request(), body: 'Changed message under the same identity.' });
  await assert.rejects(dispatchBound(bindNativeEvent(different, p), transport), /another payload/);
  const remapped = { ...p, recipient: { ...p.recipient, endpoint: 'http://127.0.0.1:10' } };
  await assert.rejects(dispatchBound(bindNativeEvent(e, remapped), transport), /another payload/);
  assert.equal(transport.state.posts, 1);
  const files = await readdir(p.stateDirectory); assert.equal(files.filter(f => f.endsWith('.json')).length, 1);
  const persisted = await readFile(path.join(p.stateDirectory, files[0]), 'utf8'); assert.ok(!persisted.includes('fake-test-only'));
}));

test('timeout after admission reconciles; timeout without evidence stays unknown without resending', () => fixture(async root => {
  const p = profile(root); const bound = bindNativeEvent(event(root), p); const accepted = fakeTransport(root, { fail: true });
  assert.equal((await dispatchBound(bound, accepted)).state, 'accepted-reconciled'); assert.equal(accepted.state.posts, 1);
  const otherRequest = { ...request(), messageId: 'message-test-unknown' };
  const other = bindNativeEvent(event(root, otherRequest), p); const uncertain = fakeTransport(root, { fail: true, record: false });
  assert.equal((await dispatchBound(other, uncertain)).state, 'unknown');
  assert.equal((await dispatchBound(other, uncertain)).state, 'unknown');
  assert.equal(uncertain.state.posts, 1);
}));

test('v2 queued inbox admission reconciles without claiming the recipient read or completed it', () => fixture(async root => {
  const p = profile(root); p.recipient.endpoint += '/api';
  const bound = bindNativeEvent(event(root), p);
  const transport = fakeTransport(root, { fail: true, inboxOnly: true });
  const first = await dispatchBound(bound, transport);
  assert.equal(first.state, 'accepted-reconciled'); assert.equal(transport.state.markers.length, 0);
  const second = await dispatchBound(bound, transport);
  assert.equal(second.repeated, true); assert.equal(transport.state.posts, 1);
}));

test('simultaneous duplicate cannot pass the per-message send lock', () => fixture(async root => {
  let admitted; const entered = new Promise(resolve => { admitted = resolve; });
  let release; const hold = new Promise(resolve => { release = resolve; });
  const transport = fakeTransport(root, { onPost: async () => { admitted(); await hold; } });
  const bound = bindNativeEvent(event(root), profile(root));
  const first = dispatchBound(bound, transport); await entered;
  await assert.rejects(dispatchBound(bound, transport), /locked/);
  release(); assert.equal((await first).state, 'accepted'); assert.equal(transport.state.posts, 1);
}));

test('missing credential and wrong actual route cause no POST', () => fixture(async root => {
  const bound = bindNativeEvent(event(root), profile(root)); const transport = fakeTransport(root, { wrongTarget: true });
  await assert.rejects(dispatchBound(bound, { ...transport, env: {} }), /unavailable/);
  await assert.rejects(dispatchBound(bound, transport), /did not verify/); assert.equal(transport.state.posts, 0);
}));

test('an HTTP 200 web page is not a v2 delivery receipt', () => fixture(async root => {
  const bound = bindNativeEvent(event(root), profile(root));
  const transport = fakeTransport(root, { record: false });
  const html = () => new Response('<html>not an API receipt</html>', { headers: { 'Content-Type': 'text/html' } });
  await assert.rejects(dispatchBound(bound, { env, fetchImpl: async () => html() }), /non-JSON/);
  assert.equal(transport.state.posts, 0);
  const fetchImpl = async (url, init) => {
    const response = await transport.fetchImpl(url, init);
    return init.method === 'POST' ? html() : response;
  };
  assert.equal((await dispatchBound(bound, { env, fetchImpl })).state, 'unknown');
  assert.equal((await dispatchBound(bound, { env, fetchImpl })).state, 'unknown');
  assert.equal(transport.state.posts, 1);
}));

test('real loopback HTTP fixture verifies the route and receives one correlated message', () => fixture(async root => {
  let posts = 0; let text;
  const server = createServer(async (req, res) => {
    assert.equal(req.headers.authorization, 'Basic ' + Buffer.from('fixture:fake-test-only').toString('base64'));
    if (req.method === 'POST') {
      assert.equal(req.url.split('?')[0], '/api/session/ses_fixtureworker0002/prompt');
      let body = ''; for await (const chunk of req) body += chunk;
      const value = JSON.parse(body); assert.equal(value.resume, true);
      text = value.text; posts++; res.writeHead(200, { 'Content-Type': 'application/json' }); res.end(JSON.stringify({ data: { id: 'message_fixture', type: 'user', payload: { text } } }));
    } else {
      assert.equal(req.url.split('?')[0], '/api/session/ses_fixtureworker0002');
      res.setHeader('Content-Type', 'application/json'); res.end(JSON.stringify({ data: { id: 'ses_fixtureworker0002', location: { directory: root } } }));
    }
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  try {
    const p = profile(root); p.recipient.endpoint = `http://127.0.0.1:${server.address().port}`;
    let output;
    try { output = await handleNativeEvent(event(root), p, { env }); }
    catch (error) { throw new Error(`Loopback fixture request failed: ${error.cause?.code || error.code || error.message}`, { cause: error }); }
    assert.equal(JSON.parse(output.hookSpecificOutput.additionalContext).state, 'accepted');
    assert.match(text, /correlation_id=correlation-test-0001/); assert.equal(posts, 1);
  } finally { await new Promise(resolve => server.close(resolve)); }
}));

test('MCP tool only prepares; native hook refuses disabled configuration without leaking input', () => fixture(async root => {
  const script = fileURLToPath(new URL('../adapters/codex/source-mcp.mjs', import.meta.url));
  const input = JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: 'prepare_message', arguments: request() } }) + '\n';
  const output = spawnSync(process.execPath, [script], { input, encoding: 'utf8' });
  assert.equal(output.status, 0); assert.equal(JSON.parse(output.stdout).result.structuredContent.dispatched, false);
  const hook = fileURLToPath(new URL('../adapters/codex/native-hook.mjs', import.meta.url));
  const template = fileURLToPath(new URL('../adapters/codex/hook-profile.template.json', import.meta.url));
  const refused = spawnSync(process.execPath, [hook, template], { input: JSON.stringify(event(root, { ...request(), body: 'private-synthetic-message' })), encoding: 'utf8' });
  assert.equal(refused.status, 1); assert.ok(!refused.stdout.includes('private-synthetic-message')); assert.ok(!refused.stdout.includes('permissionDecision'));
}));
