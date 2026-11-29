import { tool, type ToolContext } from '@opencode-ai/plugin';
import { callSourceTool } from '../shared-message-client.mjs';

// ToolContext is supplied by OpenCode, not by the model's tool arguments.
async function invoke(name: string, args: object, context: ToolContext) {
  const result = await callSourceTool({ name, args, context });
  if (result.isError) throw new Error(result.content?.[0]?.text || 'Shared message request failed.');
  return JSON.stringify(result.structuredContent);
}

const messageId = tool.schema.string().regex(/^dm_[a-f0-9]{32}$/);

export const send_message_to_dot = tool({
  description: 'Deliberately send this bounded text/reference to dot. Accepted means stored; callback receipt and a reply are separate states. Ordinary TUI output is never sent.',
  args: {
    recipient: tool.schema.literal('dot-main'),
    text: tool.schema.string().min(1).max(20000),
    artifactRef: tool.schema.string().max(512).optional(),
    correlationId: tool.schema.string().regex(/^[A-Za-z0-9._:-]{1,96}$/).optional(),
    idempotencyKey: tool.schema.string().regex(/^[A-Za-z0-9._:-]{8,128}$/),
  },
  execute: (args, context) => invoke('send_message_to_dot', args, context),
});

export const get_message_status = tool({
  description: 'Read only your explicit message receipt without resending.',
  args: { messageId },
  execute: (args, context) => invoke('get_message_status', args, context),
});

export const read_reply = tool({
  description: 'Read your correlated reply, optionally waiting up to 10 seconds. Pending is not failure and does not resend.',
  args: { messageId, waitMs: tool.schema.number().int().min(0).max(10000).optional() },
  execute: (args, context) => invoke('read_reply', args, context),
});
