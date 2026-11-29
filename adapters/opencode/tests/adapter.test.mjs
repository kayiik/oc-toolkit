import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { nativeOrigin, callSourceTool } from '../shared-message-client.mjs';

const origin = { sessionID: 'ses_abcdefgh12345678', directory: String.raw`C:\work\example`, abort: new AbortController().signal };
test('native context fails closed before process spawn', async () => {
  for (const context of [null, {}, { ...origin, sessionID: 'other' }, { ...origin, directory: 'relative' }, { ...origin, directory: '' }]) {
    assert.throws(() => nativeOrigin(context), /native/);
  }
  let called = false;
  await assert.rejects(callSourceTool({ name: 'message_reply', args: {}, context: origin, spawnProcess: () => { called = true; } }), /not available/);
  await assert.rejects(callSourceTool({ name: 'read_reply', args: {}, context: {}, spawnProcess: () => { called = true; } }), /native/);
  assert.equal(called, false);
});

test('two callers use the same source tool without user-supplied identity', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'shared-adapter-'));
  try {
    const config = join(dir, 'registration.json');
    const profile = join(dir, 'config.json');
    await writeFile(profile, JSON.stringify({ opencode: { passwordEnv: 'TEST_SHARED_MESSAGE_PASSWORD' } }));
    await writeFile(config, JSON.stringify({ schemaVersion: 1, scriptPath: String.raw`C:\backend\session-mcp-native.ps1`, configPath: profile }));
    const calls = [];
    function mockSpawn(command, argv, options) {
      const child = new EventEmitter();
      child.stdout = new EventEmitter(); child.stdout.setEncoding = () => {};
      child.stderr = new EventEmitter(); child.stderr.resume = () => {};
      child.stdin = new EventEmitter();
      child.stdin.end = data => {
        calls.push({ command, argv, options, requests: data.trim().split('\n').map(JSON.parse) });
        queueMicrotask(() => { child.stdout.emit('data', JSON.stringify({ jsonrpc: '2.0', id: 2, result: { isError: false, structuredContent: { accepted: true } } }) + '\n'); child.emit('close', 0); });
      };
      return child;
    }
    process.env.TEST_SHARED_MESSAGE_PASSWORD = 'mock-only-password';
    try {
      for (const context of [origin, { ...origin, sessionID: 'ses_different123456', directory: String.raw`C:\work\other` }]) {
        const result = await callSourceTool({ name: 'send_message_to_dot', args: { recipient: 'dot-main', text: 'hello', idempotencyKey: 'unique-key' }, context, spawnProcess: mockSpawn, registrationURL: config });
        assert.equal(result.structuredContent.accepted, true);
      }
    } finally { delete process.env.TEST_SHARED_MESSAGE_PASSWORD; }
    assert.equal(calls.length, 2);
    assert.equal(calls[0].argv.includes('-OriginSessionId'), false);
    assert.equal(calls[0].argv.includes(origin.sessionID), false);
    assert.equal(calls[1].options.env.COORD_MESSAGING_CALLER_SESSION_ID, 'ses_different123456');
    assert.equal(calls[1].options.env.COORD_MESSAGING_CALLER_DIRECTORY, String.raw`C:\work\other`);
    assert.equal(calls[0].requests.at(-1).params.name, 'send_message_to_dot');
    assert.equal(calls[0].argv.includes('hello'), false);
    assert.equal(calls[0].options.env.OPENAI_API_KEY, undefined);
    assert.equal(calls[0].options.env.TEST_SHARED_MESSAGE_PASSWORD, 'mock-only-password');
  } finally { await rm(dir, { recursive: true, force: true }); }
});

test('missing registered profile fails before native process spawn', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'shared-adapter-missing-profile-'));
  try {
    const config = join(dir, 'registration.json');
    await writeFile(config, JSON.stringify({ schemaVersion: 1, scriptPath: String.raw`C:\backend\session-mcp-native.ps1`, configPath: join(dir, 'missing-profile.json') }));
    let called = false;
    await assert.rejects(
      callSourceTool({ name: 'send_message_to_dot', args: { recipient: 'dot-main', text: 'test', idempotencyKey: 'missing-profile-key' }, context: origin, registrationURL: config, spawnProcess: () => { called = true; } }),
      /profile is not accessible.*No message was sent.*project-local/i,
    );
    assert.equal(called, false);
  } finally { await rm(dir, { recursive: true, force: true }); }
});
