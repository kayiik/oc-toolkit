import { callSourceTool } from './shared-message-client.mjs';

const idSchema = { type: 'string', pattern: '^dm_[a-f0-9]{32}$' };
const definitions = [
  {
    operation: 'send_message_to_dot',
    description: 'Send an explicit, native-bound message to dot-main. Acceptance, callback delivery, and a correlated reply are distinct states.',
    input: {
      type: 'object', additionalProperties: false,
      properties: {
        recipient: { type: 'string', enum: ['dot-main'] },
        text: { type: 'string', minLength: 1, maxLength: 20000 },
        artifactRef: { type: 'string', maxLength: 512 },
        correlationId: { type: 'string', pattern: '^[A-Za-z0-9._:-]{1,96}$' },
        idempotencyKey: { type: 'string', pattern: '^[A-Za-z0-9._:-]{8,128}$' },
      },
      required: ['recipient', 'text', 'idempotencyKey'],
    },
  },
  {
    operation: 'get_message_status',
    description: 'Read only your own explicit message status by its saved messageId, without sending again.',
    input: { type: 'object', additionalProperties: false, properties: { messageId: idSchema }, required: ['messageId'] },
  },
  {
    operation: 'read_reply',
    description: 'Read only your own correlated dot reply. A pending reply does not authorize another send.',
    input: {
      type: 'object', additionalProperties: false,
      properties: { messageId: idSchema, waitMs: { type: 'integer', minimum: 0, maximum: 10000 } },
      required: ['messageId'],
    },
  },
];

export async function registerSharedMessageV2(ctx, { callSource = callSourceTool } = {}) {
  return ctx.tool.transform(editor => {
    for (const definition of definitions) {
      const name = `shared-message_${definition.operation}`;
      // Never replace an existing tool, whether it is the legacy adapter or
      // another owner-managed registration with the same effective name.
      if (editor.get(name)) continue;
      editor.add({
        name,
        description: definition.description,
        input: definition.input,
        options: { codemode: false },
        async execute(args, execution) {
          if (!args || typeof args !== 'object' || Array.isArray(args) ||
              Object.keys(args).some(key => !Object.hasOwn(definition.input.properties, key))) {
            throw new Error('Unexpected source-tool field. Source identity comes only from native execution context.');
          }
          if (!execution || typeof execution.sessionID !== 'string' || !/^ses_[A-Za-z0-9]{8,128}$/.test(execution.sessionID)) {
            throw new Error('A real native tool execution session is required.');
          }
          const signal = execution.signal;
          if (signal?.aborted) throw new Error('Shared source call was cancelled before dispatch.');
          // V2's native Tool.Context supplies sessionID, not a directory. Ask
          // that native session for its actual location; ctx.location is only
          // the plugin instance's location and may belong to another session.
          const session = await ctx.session.get({ sessionID: execution.sessionID });
          if (session?.id !== execution.sessionID || typeof session.location?.directory !== 'string') {
            throw new Error('The native server did not confirm the executing session and its actual directory.');
          }
          const result = await callSource({
            name: definition.operation,
            args,
            context: { sessionID: execution.sessionID, directory: session.location.directory, abort: signal },
          });
          if (!result || result.isError) throw new Error(result?.content?.[0]?.text || 'Shared source request failed.');
          if (!result.structuredContent) throw new Error('Shared source returned no structured receipt.');
          return { content: JSON.stringify(result.structuredContent) };
        },
      });
    }
  });
}
