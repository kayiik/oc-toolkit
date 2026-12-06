import { readFile, open, lstat, unlink } from 'node:fs/promises';
import path from 'node:path';
import { execFile } from 'node:child_process';
import { messageHash as hash, safeDirectory, writeAtomic as atomic } from '../peer-state.mjs';

export const toolName = 'mcp__coordination__prepare_message';
export const dotToolName = 'mcp__coordination__prepare_dot_request';
const safeId = /^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$/;
const nativeId = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const object = value => value && typeof value === 'object' && !Array.isArray(value);

export function requestOf(value) {
  const allowed = ['target', 'messageId', 'correlationId', 'kind', 'body', 'replyTo'];
  if (!object(value) || Object.keys(value).some(k => !allowed.includes(k))) throw new Error('Unexpected message field. Source identity is supplied only by the native hook.');
  for (const k of ['messageId', 'correlationId']) if (typeof value[k] !== 'string' || !safeId.test(value[k])) throw new Error(`Invalid ${k}.`);
  if (typeof value.target !== 'string' || !/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(value.target)) throw new Error('Invalid target alias.');
  if (!['ask', 'answer'].includes(value.kind)) throw new Error('Invalid message kind.');
  if (typeof value.body !== 'string' || !value.body.trim() || value.body.length > 4000) throw new Error('Message body must contain 1-4000 characters.');
  if (value.kind === 'answer' && !value.replyTo) throw new Error('An answer requires replyTo.');
  if (value.replyTo !== undefined && (typeof value.replyTo !== 'string' || !safeId.test(value.replyTo))) throw new Error('Invalid replyTo.');
  return { target: value.target, messageId: value.messageId, correlationId: value.correlationId, kind: value.kind, body: value.body, replyTo: value.replyTo ?? null };
}

export function prepare(value) {
  const request = requestOf(value);
  return { prepared: true, dispatched: false, requestHash: hash(request), detail: 'Prepared only. The reviewed Codex PostToolUse hook must bind and dispatch this request.' };
}

function absolute(value, name) {
  if (typeof value !== 'string' || !path.isAbsolute(value)) throw new Error(`${name} must be an absolute path.`);
  return path.resolve(value);
}

export function bindNativeIdentity(event, profile, expectedTool, expectedHash) {
  // This entrypoint consumes the reviewed host callback directly. It must never
  // be exposed as an MCP tool taking model-supplied session/cwd arguments.
  if (!object(event) || event.hook_event_name !== 'PostToolUse' || event.tool_name !== expectedTool) throw new Error('Not a matching native PostToolUse callback.');
  if (profile.schemaVersion !== 1 || profile.enabled !== true) throw new Error('Codex peer profile is disabled or unsupported.');
  if (!nativeId.test(event.session_id ?? '') || !safeId.test(event.turn_id ?? '') || !safeId.test(event.tool_use_id ?? '')) throw new Error('Native session, turn or tool-call identity is missing or unsupported.');
  const workspace = absolute(event.cwd, 'Native workspace');
  if (workspace !== absolute(profile.workspace, 'Profile workspace') || !Array.isArray(profile.sourceSessionIds) || !profile.sourceSessionIds.includes(event.session_id)) throw new Error('Native source is not enrolled for this exact workspace.');
  const response = event.tool_response;
  const prepared = response?.structuredContent;
  if (!object(response) || response.isError || prepared?.prepared !== true || prepared.dispatched !== false || prepared.requestHash !== expectedHash) throw new Error('Successful matching prepared-tool result is required.');
  return { harness: 'codex', sessionId: event.session_id, workspace, turnId: event.turn_id, toolCallId: event.tool_use_id };
}

export function bindNativeEvent(event, profile) {
  const request = requestOf(event?.tool_input);
  const source = bindNativeIdentity(event, profile, toolName, hash(request));
  const recipient = profile.recipient;
  if (!object(recipient) || recipient.alias !== request.target || recipient.harness !== 'opencode' || !/^ses_[A-Za-z0-9]{8,128}$/.test(recipient.sessionId ?? '')) throw new Error('Target is not an enrolled OpenCode recipient.');
  const endpoint = new URL(recipient.endpoint);
  if (!['http:', 'https:'].includes(endpoint.protocol) || !['127.0.0.1', '[::1]'].includes(endpoint.hostname) || endpoint.username || endpoint.password || endpoint.search || endpoint.hash || !['/', '/api', '/api/'].includes(endpoint.pathname)) throw new Error('Recipient must use an explicit credential-free loopback endpoint.');
  if (!/^[A-Za-z_][A-Za-z0-9_]{0,127}$/.test(recipient.passwordEnv ?? '')) throw new Error('Invalid password environment reference.');
  return {
    request,
    source,
    recipient: { ...recipient, workspace: absolute(recipient.workspace, 'Recipient workspace'), endpoint: endpoint.origin },
    stateDirectory: absolute(profile.stateDirectory, 'State directory'),
  };
}

export async function dispatchBound(bound, { fetchImpl = fetch, env = process.env } = {}) {
  const { request, source, recipient, stateDirectory } = bound;
  const password = env[recipient.passwordEnv];
  if (!password) throw new Error('The configured OpenCode credential reference is unavailable.');
  await safeDirectory(stateDirectory);
  const identity = { source: { harness: source.harness, sessionId: source.sessionId, workspace: source.workspace }, target: { sessionId: recipient.sessionId, workspace: recipient.workspace, endpoint: recipient.endpoint }, messageId: request.messageId };
  // A route change must not create a fresh idempotency namespace for an old ID.
  // The full recipient mapping stays pinned in the saved identity below.
  const key = hash({ source: identity.source, messageId: request.messageId });
  const file = path.join(stateDirectory, `${key}.json`);
  let lock;
  try { lock = await open(`${file}.lock`, 'wx'); }
  catch (e) { if (e.code === 'EEXIST') throw new Error('This message is locked; inspect its receipt before recovery. No send was attempted.'); throw e; }
  try {
    const payloadHash = hash(request);
    let record;
    try {
      if ((await lstat(file)).isSymbolicLink()) throw new Error('Linked receipt refused.');
      record = JSON.parse(await readFile(file, 'utf8'));
    }
    catch (e) { if (e.code !== 'ENOENT') throw new Error('Existing receipt is unreadable; no send was attempted.'); }
    if (record && (record.payloadHash !== payloadHash || JSON.stringify(record.identity) !== JSON.stringify(identity))) throw new Error('Message identity was already used for another payload.');
    const headers = { Authorization: `Basic ${Buffer.from(`${recipient.username || 'opencode'}:${password}`).toString('base64')}` };
    const directory = encodeURIComponent(recipient.workspace);
    const marker = `[hcoord-peer:${key}]`;
    async function call(suffix, options = {}) {
      const response = await fetchImpl(`${recipient.endpoint}/api${suffix}`, { ...options, headers: { ...headers, ...options.headers }, redirect: 'error', signal: AbortSignal.timeout(10000) });
      if (!response.ok) throw new Error('OpenCode request failed.');
      const contentType = response.headers.get('content-type');
      if (contentType && !contentType.toLowerCase().startsWith('application/json')) throw new Error('OpenCode returned non-JSON content; check the v2 API endpoint.');
      return response;
    }
    async function markerExists() {
      const response = await call(`/session/${encodeURIComponent(recipient.sessionId)}/message?limit=100&order=desc&directory=${directory}`);
      const wire = await response.json();
      const messages = wire?.data ?? wire;
      if (!Array.isArray(messages)) throw new Error('Unsupported message response.');
      if (messages.some(m => typeof m.text === 'string' && m.text.includes(marker) || (m.content ?? m.parts)?.some(p => p.type === 'text' && typeof p.text === 'string' && p.text.includes(marker)))) return true;
      const inboxResponse = await call(`/session/${encodeURIComponent(recipient.sessionId)}/inbox?directory=${directory}`);
      const inboxWire = await inboxResponse.json();
      const inbox = inboxWire?.data ?? inboxWire;
      if (!Array.isArray(inbox)) throw new Error('Unsupported inbox response.');
      return inbox.some(item => typeof item.payload?.text === 'string' && item.payload.text.includes(marker));
    }
    if (record) {
      if (record.state === 'accepted' || record.state === 'accepted-reconciled') return { ...record, repeated: true };
      // Existing prepared/attempted/unknown records never authorize another POST.
      try { if (await markerExists()) { record.state = 'accepted-reconciled'; record.acceptedAt = new Date().toISOString(); await atomic(file, record); } } catch { /* Keep the uncertain outcome durable. */ }
      return { ...record, repeated: true };
    }
    const response = await call(`/session/${encodeURIComponent(recipient.sessionId)}?directory=${directory}`);
    const wire = await response.json();
    const session = wire?.data ?? wire;
    if (session.id !== recipient.sessionId || absolute(session.location?.directory ?? session.directory, 'Verified recipient workspace') !== recipient.workspace) throw new Error('OpenCode did not verify the enrolled recipient and exact workspace.');
    record = { schemaVersion: 1, identity, payloadHash, sourceTurnId: source.turnId, sourceToolCallId: source.toolCallId, marker, state: 'prepared', preparedAt: new Date().toISOString(), acceptedAt: null };
    await atomic(file, record);
    record.state = 'unknown'; record.attemptedAt = new Date().toISOString(); await atomic(file, record);
    const header = `[hcoord/v0.2 message_id=${request.messageId} correlation_id=${request.correlationId} kind=${request.kind} from=codex:${source.sessionId}${request.replyTo ? ` reply_to=${request.replyTo}` : ''}]`;
    try {
      await call(`/session/${encodeURIComponent(recipient.sessionId)}/prompt?directory=${directory}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ text: `${marker}\n${header}\n${request.body}`, resume: true, delivery: 'queue' }) });
      record.state = 'accepted'; record.acceptedAt = new Date().toISOString();
    } catch {
      try { if (await markerExists()) { record.state = 'accepted-reconciled'; record.acceptedAt = new Date().toISOString(); } } catch { /* No retry. */ }
    }
    await atomic(file, record);
    return record;
  } finally { await lock.close(); await unlink(`${file}.lock`); }
}

export async function handleNativeEvent(event, profile, dependencies) {
  if (event?.hook_event_name === 'PostToolUse' && event.tool_name === dotToolName) {
    const { handleCodexDotEvent } = await import('../dot/codex-source-client.mjs');
    return handleCodexDotEvent(event, profile, dependencies);
  }
  if (event?.hook_event_name !== 'PostToolUse' || event.tool_name !== toolName) return {};
  const bound = bindNativeEvent(event, profile);
  const receipt = profile.binaryPath === undefined ? await dispatchBound(bound, dependencies) : await new Promise((resolve, reject) => {
    const binary = absolute(profile.binaryPath, 'Rust executable');
    const env = {};
    for (const key of ['SystemRoot','WINDIR','TEMP','TMP','USERPROFILE','LOCALAPPDATA',bound.recipient.passwordEnv]) if (process.env[key]) env[key]=process.env[key];
    const child = execFile(binary, ['codex-peer-worker'], { env, timeout: 45000, maxBuffer: 65536, windowsHide: true }, (error, output) => {
      if (error) { reject(new Error('Peer worker failed. Inspect its existing receipt.')); return; }
      try { resolve(JSON.parse(output)); } catch { reject(new Error('Peer worker returned no valid receipt.')); }
    });
    child.stdin.on('error', () => {});
    child.stdin.end(JSON.stringify(bound));
  });
  return { hookSpecificOutput: { hookEventName: 'PostToolUse', additionalContext: JSON.stringify({ messageId: bound.request.messageId, correlationId: bound.request.correlationId, state: receipt.state, repeated: !!receipt.repeated, detail: 'Transport receipt only; recipient response and task completion require separate evidence.' }) } };
}
