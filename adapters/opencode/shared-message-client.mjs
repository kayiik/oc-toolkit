import { spawn } from 'node:child_process';
import { readFile } from 'node:fs/promises';

const registration = new URL('./shared-message-registration.json', import.meta.url);
const sourceTools = new Set(['send_message_to_dot', 'get_message_status', 'read_reply']);

async function readRegisteredJson(file, label) {
  try {
    return JSON.parse(await readFile(file, 'utf8'));
  } catch (error) {
    if (error?.code === 'ENOENT') {
      throw new Error(`Shared messaging ${label} is not accessible to this native tool runtime: ${file}. No message was sent. Use an approved project-local installation/profile or grant this runtime read access to the registered path.`);
    }
    throw error;
  }
}

export function nativeOrigin(context) {
  if (!context || typeof context.sessionID !== 'string' || !/^ses_[A-Za-z0-9]{8,128}$/.test(context.sessionID)) {
    throw new Error('OpenCode native sessionID is missing or invalid; shared messaging was not called.');
  }
  if (typeof context.directory !== 'string' || !context.directory.trim()) {
    throw new Error('OpenCode native directory is missing; shared messaging was not called.');
  }
  // An absolute path is required. A worktree root is not a substitute for the
  // session's actual directory; the backend validates the exact route again.
  const isAbsolute = /^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+[\\/]|\/)/.test(context.directory);
  if (!isAbsolute || /[\x00-\x1f]/.test(context.directory)) {
    throw new Error('OpenCode native directory must be an absolute path; shared messaging was not called.');
  }
  if (context.abort?.aborted) throw new Error('Shared message call aborted before dispatch.');
  return { sessionId: context.sessionID, directory: context.directory };
}

export async function callSourceTool({ name, args, context, spawnProcess = spawn, registrationURL = registration }) {
  if (!sourceTools.has(name)) throw new Error('This tool is not available to a source session.');
  const { sessionId, directory } = nativeOrigin(context);
  const config = await readRegisteredJson(registrationURL, 'registration');
  const rust = config.schemaVersion === 2;
  if ((!rust && (config.schemaVersion !== 1 || typeof config.scriptPath !== 'string' || !config.scriptPath)) ||
      (rust && (typeof config.binaryPath !== 'string' || !/^(?:[A-Za-z]:[\\/]|\/)/.test(config.binaryPath))) ||
      typeof config.configPath !== 'string' || !config.configPath) throw new Error('Shared messaging registration is invalid.');
  const profile = await readRegisteredJson(config.configPath, 'profile');
  const passwordEnv = profile?.opencode?.passwordEnv;
  if (typeof passwordEnv !== 'string' || !/^[A-Za-z_][A-Za-z0-9_]{0,127}$/.test(passwordEnv) ||
      passwordEnv === 'COORD_MESSAGING_CALLER_SESSION_ID' || passwordEnv === 'COORD_MESSAGING_CALLER_DIRECTORY') {
    throw new Error('Shared messaging profile password environment reference is invalid.');
  }
  const env = {};
   for (const key of ['PATH', 'Path', 'SystemRoot', 'WINDIR', 'TEMP', 'TMP', 'USERPROFILE', 'HOMEDRIVE', 'HOMEPATH', 'APPDATA', 'LOCALAPPDATA', 'COMSPEC', 'PATHEXT', 'PSMODULEPATH']) {
     if (process.env[key]) env[key] = process.env[key];
   }
   if (process.env[passwordEnv]) env[passwordEnv] = process.env[passwordEnv];
   // The source MCP reads these once at process startup and clears them before
   // handling requests. They are never part of model-controlled MCP arguments.
   env.COORD_MESSAGING_CALLER_SESSION_ID = sessionId;
   env.COORD_MESSAGING_CALLER_DIRECTORY = directory;
   // The text remains on stdin; never pass message contents as process arguments.
   return await new Promise((resolve, reject) => {
     const child = spawnProcess(rust ? config.binaryPath : 'pwsh', rust
       ? ['dot-source', '--profile', config.configPath]
       : ['-NoProfile', '-File', config.scriptPath, '-Config', config.configPath], { env, windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'] });
    let output = '';
    let failure;
    const stop = () => {
      failure ??= new Error('Shared message call interrupted; outcome may be accepted. Reconcile with the same idempotency key.');
      child.kill();
    };
    const timeout = setTimeout(stop, 30000);
    context.abort?.addEventListener('abort', stop, { once: true });
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', chunk => {
      output += chunk;
      if (Buffer.byteLength(output) > 524288) {
        failure = new Error('Shared message response exceeds bound.');
        child.kill();
      }
    });
    child.stderr.resume(); // Never surface transcript or credential material from stderr.
    child.stdin.on('error', () => {});
    child.on('error', error => { failure = error; });
    child.on('close', code => {
      clearTimeout(timeout);
      context.abort?.removeEventListener('abort', stop);
      if (failure) return reject(failure);
      if (code !== 0) return reject(new Error('Shared source MCP failed to start or validate the caller route.'));
      try {
        const replies = output.split(/\r?\n/).filter(Boolean).map(line => JSON.parse(line));
        const answer = replies.find(reply => reply.id === 2);
        if (!answer || answer.error) throw new Error('Shared source MCP returned a protocol error.');
        resolve(answer.result);
      } catch (error) { reject(error); }
    });
    child.stdin.end([
      { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2026-07-28', capabilities: {}, clientInfo: { name: 'shared-message-opencode', version: '0.1.0' } } },
      { jsonrpc: '2.0', method: 'notifications/initialized', params: {} },
      { jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name, arguments: args } },
    ].map(value => JSON.stringify(value)).join('\n') + '\n');
  });
}
