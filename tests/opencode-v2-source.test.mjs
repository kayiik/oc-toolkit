import { test } from 'node:test';
import assert from 'node:assert/strict';
import { registerSharedMessageV2 } from '../adapters/opencode/shared-message-v2.mjs';

const first = 'ses_nativefirst0001';
const second = 'ses_nativesecond0002';
const request = { recipient: 'dot-main', text: 'A bounded native-source fixture.', idempotencyKey: 'v2-fixture-message' };
async function fixture(options = {}) {
  const tools = new Map(options.existing ?? []);
  const calls = [];
  const reads = [];
  const ctx = {
    location: { directory: 'C:\\wrong-plugin-instance' },
    session: {
      get: async input => {
        reads.push(input);
        return options.metadata ?? { id: input.sessionID, location: { directory: `C:\\actual\\${input.sessionID}` } };
      },
    },
    tool: { transform: async fn => fn({ get: id => tools.get(id), add: tool => tools.set(tool.name, tool) }) },
  };
  await registerSharedMessageV2(ctx, {
    callSource: async value => {
      calls.push(value);
      return options.result ?? { structuredContent: { accepted: true, messageId: 'dm_' + '1'.repeat(32) } };
    },
  });
  return { tools, calls, reads };
}
const send = f => f.tools.get('shared-message_send_message_to_dot');

test('v2 registers exactly three source-only tools with no caller identity in their schemas', async () => {
  const f = await fixture();
  assert.equal(f.tools.size, 3);
  for (const tool of f.tools.values()) {
    assert.equal(tool.input.additionalProperties, false);
    assert.equal(tool.options.codemode, false);
    for (const key of ['sessionID', 'sessionId', 'directory', 'origin', 'harness']) assert.equal(Object.hasOwn(tool.input.properties, key), false);
  }
});

test('v2 binds each invocation to its native session location, not the plugin instance', async () => {
  const f = await fixture();
  await send(f).execute(request, { sessionID: first });
  await send(f).execute(request, { sessionID: second });
  assert.deepEqual(f.reads, [{ sessionID: first }, { sessionID: second }]);
  assert.equal(f.calls[0].context.sessionID, first);
  assert.equal(f.calls[0].context.directory, `C:\\actual\\${first}`);
  assert.equal(f.calls[1].context.directory, `C:\\actual\\${second}`);
});

test('model-supplied identity and invalid native execution refuse before source lookup or dispatch', async () => {
  const f = await fixture();
  await assert.rejects(send(f).execute({ ...request, sessionID: first }, { sessionID: first }), /native execution context/);
  await assert.rejects(send(f).execute(request, {}), /native tool execution/);
  assert.equal(f.reads.length, 0);
  assert.equal(f.calls.length, 0);
});

test('mismatched or missing native session metadata refuses before a source call', async () => {
  for (const metadata of [{ id: second, location: { directory: 'C:\\wrong' } }, { id: first }]) {
    const f = await fixture({ metadata });
    await assert.rejects(send(f).execute(request, { sessionID: first }), /native server did not confirm/);
    assert.equal(f.calls.length, 0);
  }
});

test('native cancellation is respected and the execution signal is forwarded', async () => {
  const f = await fixture();
  const aborted = new AbortController(); aborted.abort();
  await assert.rejects(send(f).execute(request, { sessionID: first, signal: aborted.signal }), /cancelled/);
  assert.equal(f.reads.length, 0);
  const active = new AbortController();
  await send(f).execute(request, { sessionID: first, signal: active.signal });
  assert.equal(f.calls[0].context.abort, active.signal);
});

test('backend denial or an unstructured response is not a successful source receipt', async () => {
  const denied = await fixture({ result: { isError: true, content: [{ text: 'Source disabled.' }] } });
  await assert.rejects(send(denied).execute(request, { sessionID: first }), /Source disabled/);
  const empty = await fixture({ result: {} });
  await assert.rejects(send(empty).execute(request, { sessionID: first }), /no structured receipt/);
});

test('an existing owner-managed registration is not replaced', async () => {
  const original = { name: 'shared-message_send_message_to_dot', owner: 'existing' };
  const f = await fixture({ existing: [[original.name, original]] });
  assert.equal(f.tools.size, 3);
  assert.equal(send(f), original);
});
