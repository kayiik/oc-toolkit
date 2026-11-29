// Registration entry for an explicitly installed Copilot extension. Set these
// absolute paths in the local extension registration; no route identity is read
// from environment, CLI flags, prompt text or a recent-session lookup.
import { joinSession } from '@github/copilot-sdk/extension';
import { createSourceCore } from './source-core.mjs';

export async function registerCopilotSource({ configPath, backendPath }) {
  // Hooks and tools share a closure so the tool invocation cannot be accepted
  // before onSessionStart and an exact onPreToolUse for that same session/cwd.
  let core;
  let startup = null;
  const hooks = {
    onSessionStart: (...args) => { if (!core) { startup = args; return; } return core.hooks.onSessionStart(...args); },
    onPreToolUse: (...args) => { if (!core) throw new Error('Copilot binding is not initialized.'); return core.hooks.onPreToolUse(...args); },
    onSessionEnd: (...args) => { startup = null; return core?.hooks.onSessionEnd(...args); },
  };
  const names = ['send_message_to_dot','get_message_status','read_reply'];
  const tools = names.map(name => ({ name, parameters: { type: 'object' }, handler: (args, invocation) => core.tools.find(t => t.name === name).handler(args, invocation) }));
  const session = await joinSession({ hooks, tools });
  core = createSourceCore({ session, configPath, backendPath });
  if (startup) core.hooks.onSessionStart(...startup);
  await core.startReplyPipe();
  return core;
}
