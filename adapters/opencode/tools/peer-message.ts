import { tool, type ToolContext } from '@opencode-ai/plugin';
import { callPeerTool } from '../peer-message-client.mjs';

const id = tool.schema.string().regex(/^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$/);
const execute = async (operation: string, args: object, context: ToolContext) => JSON.stringify(await callPeerTool({ operation, args, context }));

export const send_message = tool({
  description: 'Send one explicit correlated peer message to an enrolled, already-loaded Codex session through its native queue. Source identity comes from OpenCode. Accepted is queue admission, not recipient response. Reuse the same message ID after an uncertain result.',
  args: { target: tool.schema.string(), messageId: id, correlationId: id, kind: tool.schema.enum(['ask', 'answer']), body: tool.schema.string().min(1).max(4000), replyTo: id.optional() },
  execute: (args, context) => execute('send_message', args, context),
});

export const get_message_status = tool({
  description: 'Read your own peer receipt and reconcile an uncertain native queue admission without submitting again.',
  args: { messageId: id },
  execute: (args, context) => execute('get_message_status', args, context),
});
