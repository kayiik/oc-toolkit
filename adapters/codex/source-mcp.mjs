import { createInterface } from 'node:readline';
import { prepare } from './hook-peer.mjs';
import { prepareDot } from '../dot/codex-source-client.mjs';

const schema = { type: 'object', additionalProperties: false, required: ['target', 'messageId', 'correlationId', 'kind', 'body'], properties: {
  target: { type: 'string' }, messageId: { type: 'string' }, correlationId: { type: 'string' }, kind: { enum: ['ask', 'answer'] }, body: { type: 'string', minLength: 1, maxLength: 4000 }, replyTo: { type: 'string' },
} };
const dotSchema = { type: 'object', additionalProperties: false, required: ['operation','arguments'], properties: { operation: { enum: ['send_message_to_dot','get_message_status','read_reply'] }, arguments: { type: 'object', additionalProperties: false, properties: { recipient: { type: 'string', description: 'Configured dot recipient; required for send.' }, text: { type: 'string', maxLength: 20000, description: 'Explicit message text; required for send.' }, idempotencyKey: { type: 'string', pattern: '^[A-Za-z0-9._:-]{8,128}$', description: 'Stable send identity; preserve across uncertainty.' }, artifactRef: { type: 'string', maxLength: 512 }, correlationId: { type: 'string' }, messageId: { type: 'string', pattern: '^dm_[a-f0-9]{32}$', description: 'Own returned message ID; required for status/reply reads.' }, waitMs: { type: 'integer', minimum: 0, maximum: 10000, description: 'Only for read_reply.' } } } } };
for await (const line of createInterface({ input: process.stdin, crlfDelay: Infinity })) {
  let request;
  try {
    if (Buffer.byteLength(line) > 65536) throw new Error('Request exceeds bound.');
    request = JSON.parse(line);
    if (request.id === undefined) continue;
    let result;
    if (request.method === 'initialize') result = { protocolVersion: request.params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: 'coordination-codex-source', version: '0.1.0' }, instructions: 'Tools only prepare requests. Use the reviewed native PostToolUse result as the actual receipt; preparation is not acceptance or delivery. Dot replies are passive own-source reads. Never resend uncertain operations under a new identity.' };
    else if (request.method === 'ping') result = {};
    else if (request.method === 'tools/list') result = { tools: [{ name: 'prepare_message', description: 'Prepare one explicit peer message. The reviewed Codex PostToolUse hook binds native origin and dispatches it. Without that hook this tool sends nothing. Inspect the hook receipt before retrying.', inputSchema: schema, annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true } }, { name: 'prepare_dot_request', description: 'Prepare an explicit dot send, own-message status or own correlated reply read. Sends/reads nothing without the reviewed native PostToolUse handler. No session identity arguments.', inputSchema: dotSchema, annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true } }] };
    else if (request.method === 'tools/call' && request.params?.name === 'prepare_message') {
      const value = prepare(request.params.arguments);
      result = { content: [{ type: 'text', text: JSON.stringify(value) }], structuredContent: value };
    } else if (request.method === 'tools/call' && request.params?.name === 'prepare_dot_request') {
      const value = prepareDot(request.params.arguments);
      result = { content: [{ type: 'text', text: JSON.stringify(value) }], structuredContent: value };
    } else throw new Error('Unsupported method or tool.');
    process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: request.id, result }) + '\n');
  } catch {
    process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: request?.id ?? null, error: { code: -32602, message: 'Unsupported or invalid toolkit source request.' } }) + '\n');
  }
}
