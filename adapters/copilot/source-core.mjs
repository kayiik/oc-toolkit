import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { spawn } from 'node:child_process';
import { isAbsolute, resolve } from 'node:path';

const tools = ['send_message_to_dot', 'get_message_status', 'read_reply'];
const markerId = /^dm_[a-f0-9]{32}$/;
const key = /^[A-Za-z0-9._:-]{8,128}$/;
const ids = (name) => ({ name, description: 'Explicit source-only dot messaging; accepted means stored, not answered.',
  parameters: name === 'send_message_to_dot'
    ? { type: 'object', additionalProperties: false, required: ['recipient', 'text', 'idempotencyKey'], properties: {
        recipient: { type: 'string' }, text: { type: 'string', minLength: 1, maxLength: 8000 },
        idempotencyKey: { type: 'string', pattern: key.source }, artifactRef: { type: 'string', maxLength: 512 },
        correlationId: { type: 'string', maxLength: 96 } } }
    : { type: 'object', additionalProperties: false, required: ['messageId'], properties: {
        messageId: { type: 'string', pattern: markerId.source },
        ...(name === 'read_reply' ? { waitMs: { type: 'integer', minimum: 0, maximum: 10000 } } : {}) } } });

function exactPath(value) {
  if (typeof value !== 'string' || !isAbsolute(value)) throw new Error('Native hook cwd is required and absolute.');
  return resolve(value);
}

function pipeName(configPath, id, cwd) {
  const hash = createHash('sha256').update(`${resolve(configPath).toLowerCase()}|${id}|${cwd.toLowerCase()}`).digest('hex').slice(0, 32);
  return `dotbridge-copilot-${hash}`;
}

// Inject a session and backend runner in isolated contract tests. In production
// both originate in the native SDK extension process, not tool/model arguments.
export function createSourceCore({ session, configPath, backendPath, runner = runBackend, now = Date.now }) {
  if (!session || typeof session.sessionId !== 'string' || !isAbsolute(configPath) || !isAbsolute(backendPath)) throw new Error('Native session and absolute backend paths required.');
  const config = JSON.parse(readFileSync(configPath, 'utf8'));
  const routes = config?.messaging?.copilotSources ?? [];
  const match = routes.filter(x => x.sessionId === session.sessionId);
  if (match.length !== 1) throw new Error('Current SDK session has no unique Copilot source route.');
  const route = { sessionId: match[0].sessionId, directory: exactPath(match[0].directory) };
  if ((config.policy?.maxHops ?? 99) > 2) throw new Error('Copilot source requires a two-hop policy.');
  let binding = null;
  let grant = null;
  let pipe = null;
  const assertCurrent = () => {
    if (!binding || session.sessionId !== route.sessionId || binding.sessionId !== route.sessionId || binding.directory !== route.directory) throw new Error('Copilot native source binding is unavailable or stale.');
  };
  const hooks = {
    onSessionStart(input, invocation) {
      binding = null; grant = null;
      if (invocation?.sessionId !== route.sessionId || exactPath(input?.cwd) !== route.directory) throw new Error('Copilot session-start route mismatch.');
      binding = route;
    },
    onPreToolUse(input, invocation) {
      if (!tools.includes(input?.toolName)) return;
      grant = null;
      assertCurrent();
      if (invocation?.sessionId !== route.sessionId || exactPath(input?.cwd) !== route.directory) throw new Error('Copilot pre-tool route mismatch.');
      grant = { name: input.toolName, arguments: JSON.stringify(input.toolArgs), at: now() };
    },
    onSessionEnd() { binding = null; grant = null; pipe?.close(); pipe = null; },
  };
  const invoke = async (name, args, invocation) => {
    assertCurrent();
    if (!tools.includes(name) || invocation?.sessionId !== route.sessionId || (invocation?.toolName && invocation.toolName !== name)) throw new Error('Copilot tool invocation route mismatch.');
    const current = grant;
    grant = null;
    if (!current || current.name !== name || current.arguments !== JSON.stringify(args) || now() - current.at < 0 || now() - current.at > 5000) throw new Error('Missing, stale, or mismatched native pre-tool hook.');
    if (name === 'send_message_to_dot' && (typeof args?.text !== 'string' || args.text.length > 8000)) throw new Error('Copilot text limit exceeded.');
    return runner(backendPath, configPath, { harness: 'copilot', sessionId: route.sessionId, directory: route.directory, name, arguments: args });
  };
  const definitions = tools.map(name => ({ ...ids(name), handler: (args, invocation) => invoke(name, args, invocation) }));
  async function startReplyPipe() {
    if (pipe) return;
    const name = pipeName(configPath, route.sessionId, route.directory);
    pipe = createServer(socket => {
      let input = '';
      socket.setEncoding('utf8');
      socket.setTimeout(3000, () => socket.destroy());
      socket.on('data', async chunk => {
        input += chunk;
        if (input.length > 20000) { socket.destroy(); return; }
        if (!input.includes('\n')) return;
        const line = input.slice(0, input.indexOf('\n'));
        socket.pause();
        try {
          assertCurrent();
          const request = JSON.parse(line);
          if (request.operation === 'send') {
            if (request.sessionId !== route.sessionId || exactPath(request.directory) !== route.directory || typeof request.marker !== 'string' || typeof request.text !== 'string' || request.text.length > 8000) throw new Error('Reply route or bounds mismatch.');
            await session.send({ prompt: `${request.marker}\n${request.text}`, mode: 'enqueue' });
            socket.end(JSON.stringify({ accepted: true }) + '\n');
          } else if (request.operation === 'find') {
            if (typeof request.marker !== 'string' || !/^\[dotbridge-out:req_[a-f0-9]{32} root:[A-Za-z0-9._:-]{1,96} hop:1\]$/.test(request.marker)) throw new Error('Invalid reconciliation marker.');
            const events = await session.getMessages();
            socket.end(JSON.stringify({ found: events.some(event => event.type === 'user.message' && typeof event.data?.content === 'string' && event.data.content.split(/\r?\n/, 1)[0] === request.marker) }) + '\n');
          } else throw new Error('Unsupported reply operation.');
        } catch { socket.end(JSON.stringify({ accepted: false, found: false }) + '\n'); }
      });
    });
    try { await new Promise((ok, fail) => { pipe.once('error', fail); pipe.listen(`\\\\.\\pipe\\${name}`, () => { pipe.off('error', fail); ok(); }); }); }
    catch (error) { pipe = null; throw error; }
  }
  return { hooks, tools: definitions, startReplyPipe, stop: () => { binding = null; grant = null; pipe?.close(); pipe = null; } };
}

export function runBackend(backendPath, configPath, request) {
  return new Promise((done, fail) => {
    const rust = /\.exe$/i.test(backendPath);
    const child = spawn(rust ? backendPath : 'pwsh', rust ? ['dot-copilot-worker','--profile',configPath] : ['-NoProfile', '-File', backendPath, '-Config', configPath], { stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true,
      env: { SystemRoot: process.env.SystemRoot, WINDIR: process.env.WINDIR, PATH: process.env.PATH, TEMP: process.env.TEMP, TMP: process.env.TMP } });
    let out = ''; let error = '';
    const timer = setTimeout(() => child.kill(), 17000);
    child.stdout.on('data', chunk => { out += chunk; if (out.length > 50000) child.kill(); });
    child.stderr.on('data', chunk => { error += chunk; if (error.length > 5000) child.kill(); });
    child.on('error', fail);
    child.on('close', code => {
      clearTimeout(timer);
      if (code !== 0) { fail(new Error('Copilot source worker failed.')); return; }
      try { const value = JSON.parse(out.trim()); done(value); } catch { fail(new Error('Copilot source worker returned an invalid response.')); }
    });
    child.stdin.end(JSON.stringify(request) + '\n');
  });
}
