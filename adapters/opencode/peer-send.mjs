import { readFile, open, lstat, unlink } from 'node:fs/promises';
import path from 'node:path';
import { requestOf } from '../codex/hook-peer.mjs';
import { createLocalProxy } from '../codex/local-proxy.mjs';
import { messageHash, safeDirectory, writeAtomic } from '../peer-state.mjs';

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const messageId = /^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$/;
function absolute(value) {
  if (typeof value !== 'string' || !path.isAbsolute(value)) throw new Error('Peer profile paths must be absolute.');
  return path.resolve(value);
}
function bind(origin, profile, id) {
  if (profile?.schemaVersion !== 1 || profile.enabled !== true) throw new Error('OpenCode peer messaging is disabled or unsupported.');
  if (!/^ses_[A-Za-z0-9]{8,128}$/.test(origin?.sessionId ?? '') || !messageId.test(id ?? '')) throw new Error('Native source or message ID is invalid.');
  const workspace = absolute(origin.directory);
  if (workspace !== absolute(profile.workspace) || !Array.isArray(profile.sourceSessionIds) || !profile.sourceSessionIds.includes(origin.sessionId)) throw new Error('This native OpenCode source is not enrolled for the exact workspace.');
  const target = profile.recipient;
  if (target?.harness !== 'codex' || !uuid.test(target.threadId ?? '') || typeof target.alias !== 'string') throw new Error('No exact Codex recipient is enrolled.');
  const source = { harness: 'opencode', sessionId: origin.sessionId, workspace };
  const recipient = { harness: 'codex', threadId: target.threadId, workspace: absolute(target.workspace), codexPath: absolute(profile.codexPath), alias: target.alias };
  const stateDirectory = absolute(profile.stateDirectory);
  const key = messageHash({ source, messageId: id });
  const identity = { source, target: recipient, messageId: id };
  return { identity, recipient, stateDirectory, key, file: path.join(stateDirectory, `${key}.json`) };
}
async function readRecord(file) {
  try {
    if ((await lstat(file)).isSymbolicLink()) throw new Error('Linked receipt refused.');
    return JSON.parse(await readFile(file, 'utf8'));
  } catch (error) { if (error.code === 'ENOENT') return null; throw new Error('Receipt is unreadable; no submission is permitted.'); }
}
function sameIdentity(record, identity) {
  if (record && JSON.stringify(record.identity) !== JSON.stringify(identity)) throw new Error('This message ID is pinned to another recipient mapping.');
}
async function verifyRecipient(client, recipient) {
  const value = await client.readThread(recipient.threadId); const thread = value?.thread;
  if (thread?.id !== recipient.threadId || absolute(thread.cwd) !== recipient.workspace) throw new Error('Codex did not verify the enrolled thread and exact workspace.');
  if (!['idle', 'active'].includes(thread.status?.type)) throw new Error('Recipient is not an observable already-loaded Codex session. No resume or replacement was attempted.');
  if (thread.status.type === 'active' && (!Array.isArray(thread.status.activeFlags) || thread.status.activeFlags.length)) throw new Error('Recipient is waiting for approval/input or has unsupported activity flags.');
  return thread.status.type;
}
function queueId(key) { return `${key.slice(0, 8)}-${key.slice(8, 12)}-5${key.slice(13, 16)}-a${key.slice(17, 20)}-${key.slice(20, 32)}`; }
function inputHash(input) {
  if (!Array.isArray(input) || input.length !== 1 || input[0]?.type !== 'text' || typeof input[0].text !== 'string' || (input[0].text_elements !== undefined && (!Array.isArray(input[0].text_elements) || input[0].text_elements.length))) throw new Error('Unsupported native queue input.');
  // Empty optional text_elements may be omitted or serialized by the server.
  return messageHash([{ type: 'text', text: input[0].text }]);
}
function result(record) {
  const accepted = ['accepted', 'accepted-reconciled'].includes(record.state);
  return { schemaVersion: 1, messageId: record.identity.messageId, state: record.state, target: record.identity.target, nativeQueueId: record.nativeQueueId ?? null, detail: accepted ? 'Native queue recorded the message. Automatic pickup, recipient response and task completion require separate evidence.' : 'No native queue admission is confirmed. Inspect or reconcile this receipt; do not resend with a new identity.' };
}
async function reconcile(bound, record, connect) {
  let client;
  try {
    client = await connect(bound.recipient);
    await verifyRecipient(client, bound.recipient);
    let cursor;
    for (let page = 0; page < 5; page++) {
      const listed = await client.listQueue({ threadId: bound.recipient.threadId, limit: 100, ...(cursor ? { cursor } : {}) });
      if (!Array.isArray(listed?.data)) throw new Error('Unsupported native queue response.');
      const match = listed.data.find(item => item.clientUserMessageId === record.clientUserMessageId);
      if (match) {
        if (inputHash(match.input) !== record.inputHash || typeof match.id !== 'string') throw new Error('Native queue entry conflicts with the recorded message.');
        record.state = 'accepted-reconciled'; record.nativeQueueId = match.id; record.acceptedAt = new Date().toISOString(); await writeAtomic(bound.file, record); break;
      }
      if (!listed.nextCursor) break;
      cursor = listed.nextCursor;
    }
  } catch { /* Absence, disconnection and consumed queue entries remain uncertain. */ }
  finally { await client?.close(); }
  return record;
}
export async function callPeer({ operation, args, origin, profile, abort, requestPermission }, { connect = recipient => createLocalProxy({ codexPath: recipient.codexPath, workspace: recipient.workspace }) } = {}) {
  if (!['send_message', 'get_message_status'].includes(operation)) throw new Error('Unsupported source operation.');
  if (abort?.aborted) throw new Error('Peer operation was cancelled before dispatch.');
  let request;
  if (operation === 'send_message') request = requestOf(args);
  else if (!args || Object.keys(args).some(k => k !== 'messageId') || typeof args.messageId !== 'string' || !messageId.test(args.messageId)) throw new Error('Status takes only your message ID.');
  const bound = bind(origin, profile, args.messageId);
  if (request && request.target !== bound.recipient.alias) throw new Error('Target alias is not enrolled.');
  await safeDirectory(bound.stateDirectory);
  let lock;
  try { lock = await open(`${bound.file}.lock`, 'wx'); } catch (error) { if (error.code === 'EEXIST') throw new Error('Message is locked; inspect before recovery.'); throw error; }
  try {
    let record = await readRecord(bound.file); sameIdentity(record, bound.identity);
    if (record && request && record.payloadHash !== messageHash(request)) throw new Error('Message ID was already used for different content.');
    if (operation === 'get_message_status' && !record) return { messageId: args.messageId, state: 'not-found' };
    if (record) {
      if (!['accepted', 'accepted-reconciled'].includes(record.state)) record = await reconcile(bound, record, connect);
      return { ...result(record), repeated: true };
    }
    let client;
    try {
      client = await connect(bound.recipient);
      const recipientState = await verifyRecipient(client, bound.recipient);
      if (typeof requestPermission !== 'function') throw new Error('Native tool permission handling is required before dispatch.');
      await requestPermission({ permission: 'peer-message_send_message', patterns: [`${bound.recipient.alias}:${bound.recipient.threadId}`], always: [`${bound.recipient.alias}:${bound.recipient.threadId}`], metadata: { target: bound.recipient.alias, threadId: bound.recipient.threadId, workspace: bound.recipient.workspace } });
      if (abort?.aborted) throw new Error('Peer operation was cancelled before dispatch.');
      const marker = `[hcoord-peer:${bound.key}]`;
      const header = `[hcoord/v0.2 message_id=${request.messageId} correlation_id=${request.correlationId} kind=${request.kind} from=opencode:${origin.sessionId}${request.replyTo ? ` reply_to=${request.replyTo}` : ''}]`;
      const input = [{ type: 'text', text: `${marker}\n${header}\n${request.body}`, text_elements: [] }];
      record = { schemaVersion: 1, identity: bound.identity, payloadHash: messageHash(request), inputHash: inputHash(input), clientUserMessageId: queueId(bound.key), state: 'prepared', recipientState, preparedAt: new Date().toISOString(), acceptedAt: null };
      await writeAtomic(bound.file, record);
      record.state = 'unknown'; record.attemptedAt = new Date().toISOString(); await writeAtomic(bound.file, record);
      if (abort?.aborted) throw new Error('Peer operation was cancelled before native queue submission; inspect its receipt before recovery.');
      try {
        const admission = await client.addQueue({ threadId: bound.recipient.threadId, clientUserMessageId: record.clientUserMessageId, input });
        const queued = admission?.queuedSubmission;
        if (queued?.clientUserMessageId !== record.clientUserMessageId || inputHash(queued.input) !== record.inputHash || typeof queued.id !== 'string') throw new Error('Unsupported native admission receipt.');
        record.state = 'accepted'; record.nativeQueueId = queued.id; record.acceptedAt = new Date().toISOString();
        await writeAtomic(bound.file, record);
      } catch { await client.close(); client = null; record = await reconcile(bound, record, connect); }
      return result(record);
    } finally { await client?.close(); }
  } finally { await lock.close(); await unlink(`${bound.file}.lock`); }
}
