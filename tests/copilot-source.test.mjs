import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { connect } from 'node:net';
import { createSourceCore } from '../adapters/copilot/source-core.mjs';

const dir = mkdtempSync(join(tmpdir(), 'copilot-source-core-'));
const idA = '4b9a2071-21aa-45fa-889a-7afef9d70afa';
const idB = 'e8b8a1bd-29cf-4dd3-8ab2-fd56fb9f6608';
const workspaceA = join(dir, 'alpha');
const workspaceB = join(dir, 'beta');
const configPath = join(dir, 'config.json');
writeFileSync(configPath, JSON.stringify({ messaging: { copilotSources: [
  { sessionId: idA, directory: workspaceA }, { sessionId: idB, directory: workspaceB }
] }, policy: { maxHops: 2 } }));
let assertions = 0;
function check(value, name) { assert.ok(value, name); console.log(`PASS ${name}`); assertions++; }
async function deny(action, name) { await assert.rejects(action); check(true, name); }
async function pipeRequest(name, request) {
  return new Promise((ok, fail) => {
    const socket = connect(`\\\\.\\pipe\\${name}`);
    let data = '';
    socket.on('error', fail);
    socket.on('data', chunk => { data += chunk; });
    socket.on('end', () => { try { ok(JSON.parse(data.trim())); } catch (error) { fail(error); } });
    socket.on('connect', () => socket.write(JSON.stringify(request) + '\n'));
  });
}
try {
  const calls = [];
  const inbox = [];
  const sessionA = { sessionId: idA, async send({ prompt, mode }) { calls.push({ prompt, mode }); inbox.push({ type: 'user.message', data: { content: prompt } }); return 'accepted'; }, async getMessages() { return inbox; } };
  const coreA = createSourceCore({ session: sessionA, configPath, backendPath: join(dir, 'backend.ps1'), runner: async (_backend, _config, request) => { calls.push(request); return { accepted: true }; } });
  const coreB = createSourceCore({ session: { sessionId: idB }, configPath, backendPath: join(dir, 'backend.ps1'), runner: async (_backend, _config, request) => { calls.push(request); return { accepted: true }; } });
  const sendA = coreA.tools.find(x => x.name === 'send_message_to_dot');
  const readB = coreB.tools.find(x => x.name === 'read_reply');
  const args = { recipient: 'dot-main', text: 'hello', idempotencyKey: 'copilot-key-01' };
  await deny(() => sendA.handler(args, { sessionId: idA, toolName: sendA.name }), 'absent hooks deny native tool');
  assert.throws(() => coreA.hooks.onSessionStart({ cwd: workspaceB }, { sessionId: idA })); check(true, 'wrong session-start workspace denied');
  coreA.hooks.onSessionStart({ cwd: workspaceA }, { sessionId: idA });
  assert.throws(() => coreA.hooks.onPreToolUse({ cwd: workspaceB, toolName: sendA.name, toolArgs: args }, { sessionId: idA })); check(true, 'mismatched pre-tool cwd denied');
  await deny(() => sendA.handler(args, { sessionId: idA, toolName: sendA.name }), 'failed pre-tool hook issues no grant');
  coreA.hooks.onPreToolUse({ cwd: workspaceA, toolName: sendA.name, toolArgs: args }, { sessionId: idA });
  await deny(() => sendA.handler(args, { sessionId: idB, toolName: sendA.name }), 'invocation session ID cannot borrow another hook');
  coreA.hooks.onPreToolUse({ cwd: workspaceA, toolName: sendA.name, toolArgs: args }, { sessionId: idA });
  await deny(() => sendA.handler({ ...args, text: 'tampered' }, { sessionId: idA, toolName: sendA.name }), 'hook-validated tool args cannot be swapped');
  coreA.hooks.onPreToolUse({ cwd: workspaceA, toolName: sendA.name, toolArgs: args }, { sessionId: idA });
  check((await sendA.handler(args, { sessionId: idA, toolName: sendA.name })).accepted && calls.at(-1).sessionId === idA, 'exact SDK identity routes only source tool');
  await deny(() => sendA.handler(args, { sessionId: idA, toolName: sendA.name }), 'pre-tool grant is one-use');
  coreB.hooks.onSessionStart({ cwd: workspaceB }, { sessionId: idB });
  const readArgs = { messageId: 'dm_' + 'a'.repeat(32) };
  coreB.hooks.onPreToolUse({ cwd: workspaceB, toolName: readB.name, toolArgs: readArgs }, { sessionId: idB });
  check((await readB.handler(readArgs, { sessionId: idB, toolName: readB.name })).accepted && calls.at(-1).sessionId === idB, 'second source has independent native route');
  let tick = 0;
  const stale = createSourceCore({ session: sessionA, configPath, backendPath: join(dir, 'backend.ps1'), now: () => tick, runner: async () => ({ accepted: true }) });
  stale.hooks.onSessionStart({ cwd: workspaceA }, { sessionId: idA });
  stale.hooks.onPreToolUse({ cwd: workspaceA, toolName: sendA.name, toolArgs: args }, { sessionId: idA });
  tick = 5001;
  await deny(() => stale.tools[0].handler(args, { sessionId: idA, toolName: sendA.name }), 'stale hook binding denied');
  await coreA.startReplyPipe();
  const hash = (await import('node:crypto')).createHash('sha256').update(`${configPath.toLowerCase()}|${idA}|${workspaceA.toLowerCase()}`).digest('hex').slice(0, 32);
  const name = `dotbridge-copilot-${hash}`;
  const marker = '[dotbridge-out:req_' + 'f'.repeat(32) + ' root:corr_valid hop:1]';
  check((await pipeRequest(name, { operation: 'find', marker })).found === false, 'missing SDK marker does not prove nondelivery');
  check((await pipeRequest(name, { operation: 'send', marker, text: 'reply', sessionId: idB, directory: workspaceA })).accepted === false, 'cross-origin reply routing denied');
  check((await pipeRequest(name, { operation: 'send', marker, text: 'reply', sessionId: idA, directory: workspaceA })).accepted === true && calls.at(-1).mode === 'enqueue', 'exact-origin SDK send acknowledges enqueue only');
  check((await pipeRequest(name, { operation: 'find', marker })).found === true, 'SDK user timeline marker reconciles uncertain send');
  coreA.stop(); coreB.stop(); stale.stop();
  console.log(`Copilot SDK seam: ${assertions} passed (isolated contract fixture; no live Copilot or dot transport)`);
} finally { rmSync(dir, { recursive: true, force: true }); }
