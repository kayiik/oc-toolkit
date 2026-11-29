import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawn } from 'node:child_process';
import { createSourceCore, runBackend } from '../adapters/copilot/source-core.mjs';

const root = resolve(import.meta.dirname, '..');
const dir = mkdtempSync(join(tmpdir(), 'copilot-roundtrip-'));
const id = '2acf26d3-a694-4a61-8e91-33c0acc42af6';
const other = '943ce4aa-59a9-437e-b527-c340ee74a919';
const workspace = join(dir, 'workspace');
const configPath = join(dir, 'config.json');
const backendPath = join(root, 'mcp', 'copilot-source.ps1');
const config = { schemaVersion: 1, opencode: { url: 'http://127.0.0.1:1', username: 'opencode', passwordEnv: 'COPILOT_TEST_SECRET_UNUSED', requestTimeoutSeconds: 1 },
  allowlist: [{ sessionId: 'ses_control1234', directory: dir, label: 'control', role: 'control' }],
  messaging: { enabled: true, recipient: 'dot-main', copilotSources: [{ sessionId: id, directory: workspace }, { sessionId: other, directory: join(dir, 'other') }] },
  events: { enabled: true, collectionMode: 'explicit', stateDirectory: '.state', pollLimit: 10, summaryMaxChars: 400, retentionDays: 1, callbackMode: 'disabled', allowLoopbackCallbacks: false, defaultTtlSeconds: 3600, maxTtlSeconds: 86400, maxAttempts: 2, deliveryTimeoutSeconds: 1, verificationCacheSeconds: 0 },
  policy: { maxHops: 2, maxTextChars: 8000, maxReadMessages: 20, maxReadChars: 2000 } };
writeFileSync(configPath, JSON.stringify(config));
async function powershell(code) {
  return new Promise((ok, fail) => {
    const proc = spawn('pwsh', ['-NoProfile', '-Command', code], { windowsHide: true, env: { SystemRoot: process.env.SystemRoot, WINDIR: process.env.WINDIR, PATH: process.env.PATH, TEMP: process.env.TEMP, TMP: process.env.TMP } });
    let out = ''; let err = '';
    proc.stdout.on('data', c => out += c);
    proc.stderr.on('data', c => err += c);
    proc.on('error', fail);
    proc.on('close', status => { if (status !== 0) fail(new Error(err)); else { try { ok(JSON.parse(out.trim())); } catch { fail(new Error(`Invalid fixture reply: ${out} ${err}`)); } } });
  });
}
let count = 0;
function check(value, name) { assert.ok(value, name); console.log(`PASS ${name}`); count++; }
try {
  const events = [];
  let uncertain = false;
  const session = { sessionId: id,
    async send({ prompt, mode }) { events.push({ type: 'user.message', data: { content: prompt }, mode }); if (uncertain) throw new Error('SDK response lost after store'); return 'sdk-accepted'; },
    async getMessages() { return events; } };
  const core = createSourceCore({ session, configPath, backendPath });
  core.hooks.onSessionStart({ cwd: workspace }, { sessionId: id });
  await core.startReplyPipe();
  const invoke = async (name, args) => {
    core.hooks.onPreToolUse({ cwd: workspace, toolName: name, toolArgs: args }, { sessionId: id });
    return core.tools.find(t => t.name === name).handler(args, { sessionId: id, toolName: name });
  };
  const first = await invoke('send_message_to_dot', { recipient: 'dot-main', text: 'explicit native message', idempotencyKey: 'copilot-native-key-01' });
  check(first.structuredContent.accepted && !first.structuredContent.delivered && !first.structuredContent.replyAvailable, 'one-shot source stores accepted state without pretending callback');
  const second = await invoke('send_message_to_dot', { recipient: 'dot-main', text: 'explicit native message', idempotencyKey: 'copilot-native-key-01' });
  check(second.structuredContent.deduplicated && first.structuredContent.messageId === second.structuredContent.messageId, 'same native source key deduplicates');
  const forbidden = await runBackend(backendPath, configPath, { harness: 'copilot', sessionId: other, directory: join(dir, 'other'), name: 'read_reply', arguments: { messageId: first.structuredContent.messageId } });
  check(forbidden.isError && forbidden.structuredContent.data.code === 'message_not_allowed', 'second source cannot read correlated reply');
  const modulePath = join(root, 'mcp', 'Dotbridge.psm1').replaceAll("'", "''");
  const cfg = configPath.replaceAll("'", "''");
  const reply = async (messageId, text, key, wake) => powershell(`Import-Module '${modulePath}' -Force -DisableNameChecking; $c=Read-DotbridgeConfig '${cfg}'; Reply-DotbridgeExplicitMessage $c '${messageId}' '${text}' '${key}' $${wake ? 'true' : 'false'} | ConvertTo-Json -Depth 30 -Compress`);
  const quiet = await reply(first.structuredContent.messageId, 'quiet', 'reply-quiet-001', false);
  check(quiet.state === 'reply_rejected' && events.length === 0, 'unavailable SDK quiet delivery fails closed without waking');
  const otherSent = await invoke('send_message_to_dot', { recipient: 'dot-main', text: 'uncertain path', idempotencyKey: 'copilot-native-key-02' });
  uncertain = true;
  const unknown = await reply(otherSent.structuredContent.messageId, 'wake reply', 'reply-uncertain-01', true);
  check(unknown.state === 'reply_unknown' && unknown.reconcileBeforeRetry && events.length === 1, 'lost SDK acknowledgement remains uncertain despite marker stored');
  const recovered = await reply(otherSent.structuredContent.messageId, 'wake reply', 'reply-uncertain-01', true);
  check(recovered.state === 'replied' && recovered.replyDispatchState === 'accepted-reconciled' && events.length === 1, 'same key reconciles SDK marker and never resends');
  const read = await invoke('read_reply', { messageId: otherSent.structuredContent.messageId, waitMs: 0 });
  check(read.structuredContent.replyAvailable && read.structuredContent.replyAccepted, 'own source reads exact correlated reply state');
  core.stop();
  console.log(`Copilot roundtrip: ${count} passed (isolated mock SDK and state; no live Copilot or dot transport)`);
} finally { rmSync(dir, { recursive: true, force: true }); }
