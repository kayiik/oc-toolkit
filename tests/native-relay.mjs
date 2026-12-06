// Opt-in native transport qualification. No existing server/session is a target.
import fs from 'node:fs';
import path from 'node:path';
import net from 'node:net';
import crypto from 'node:crypto';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import { fileURLToPath } from 'node:url';

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const option = name => {
  const at = process.argv.indexOf(name);
  return at < 0 ? undefined : process.argv[at + 1];
};
if (!process.argv.includes('--run-native') || !option('--opencode') || !option('--evidence')) {
  console.error('Explicit opt-in required: --run-native --opencode <executable> --evidence <private-directory>');
  process.exit(2);
}
const executable = path.resolve(option('--opencode'));
const codexExecutable = option('--codex') ? path.resolve(option('--codex')) : undefined;
const evidenceRoot = path.resolve(option('--evidence'));
fs.mkdirSync(evidenceRoot, { recursive: true });
const evidence = fs.mkdtempSync(path.join(evidenceRoot, 'native-relay-'));
const password = crypto.randomBytes(32).toString('hex');
const codexToken = crypto.randomBytes(32).toString('hex');
const children = [];
const results = [];
const addresses = [];
const report = {
  startedAt: new Date().toISOString(), evidence, results, addresses,
  qualification: 'Real isolated native services and exact sessions. Harness-driven messages; optional bounded Codex native history/experimental queue observation. Native host may consume its queue; no autonomous model/task completion is claimed.',
  realProviderCredentialsUsed: false, existingServicesOrSessionsTargeted: false,
  transportSourceHashes: Object.fromEntries(['relay.ps1', 'relay-envelope.ps1', 'followup.ps1',
    'opencode-session.ps1', 'codex-queue.ps1', 'codex-session.ps1', 'openbot-service.ps1'].map(file =>
    [`bin/${file}`, crypto.createHash('sha256').update(fs.readFileSync(path.join(root, 'bin', file))).digest('hex')])),
};
const save = () => fs.writeFileSync(path.join(evidence, 'report.json'), JSON.stringify(report, null, 2));
const check = (condition, name) => {
  results.push({ name, passed: Boolean(condition) });
  save();
  if (!condition) throw new Error(name);
};
const pause = milliseconds => new Promise(resolve => setTimeout(resolve, milliseconds));
const cleanEnvironment = () => {
  const env = { ...process.env, NO_COLOR: '1' };
  for (const key of Object.keys(env)) {
    if (/API_KEY|TOKEN|PASSWORD|SECRET/i.test(key) || /^(?:OPENCODE_|COORDINATION_|CODEX_|DOTBRIDGE_)/.test(key)) delete env[key];
  }
  return env;
};
const freePort = async () => {
  const server = net.createServer();
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const port = server.address().port;
  await new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
  return port;
};
const api = async (server, method, route, body) => {
  const response = await fetch(`${server}/api${route}`, {
    method, redirect: 'error', signal: AbortSignal.timeout(15000),
    headers: { Authorization: `Basic ${Buffer.from(`opencode:${password}`).toString('base64')}`, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (!response.ok) throw new Error(`Development API returned HTTP ${response.status}`);
  const value = await response.json();
  return value.data ?? value;
};
const relay = (state, action, args = {}) => {
  const cli = ['-NoProfile', '-NonInteractive', '-File', path.join(root, 'bin', 'relay.ps1'), action, '-StateHome', state];
  for (const [key, value] of Object.entries(args)) cli.push(`-${key}`, String(value));
  const child = spawnSync('pwsh', cli, {
    cwd: root, env: { ...cleanEnvironment(), COORD_NATIVE_PASSWORD: password, COORD_NATIVE_CODEX_TOKEN: codexToken },
    encoding: 'utf8', timeout: 45000, maxBuffer: 5_000_000,
  });
  if (child.status !== 0) throw new Error(`Development relay ${action} failed: ${(child.stderr ?? '').replaceAll(password, '<redacted>').replaceAll(codexToken, '<redacted>').slice(-1200)}`);
  return JSON.parse(child.stdout);
};
const followup = (state, action, args = {}) => {
  const cli = ['-NoProfile', '-NonInteractive', '-File', path.join(root, 'bin', 'followup.ps1'), action, '-StateHome', state];
  for (const [key, value] of Object.entries(args)) {
    cli.push(`-${key}`);
    if (value !== true) cli.push(String(value));
  }
  const child = spawnSync('pwsh', cli, {
    cwd: root, env: { ...cleanEnvironment(), COORD_NATIVE_PASSWORD: password, COORD_NATIVE_CODEX_TOKEN: codexToken },
    encoding: 'utf8', timeout: 45000, maxBuffer: 5_000_000,
  });
  if (child.status !== 0) throw new Error(`Development follow-up ${action} failed: ${(child.stderr ?? '').replaceAll(password, '<redacted>').replaceAll(codexToken, '<redacted>').slice(-1200)}`);
  return JSON.parse(child.stdout);
};
const asArray = value => Array.isArray(value) ? value : value ? [value] : [];
const codexRequest = (route, method, parameters) => {
  const quote = value => `'${value.replaceAll("'", "''")}'`;
  const script = [
    "$ErrorActionPreference='Stop'",
    ...['opencode-session.ps1', 'codex-queue.ps1', 'codex-session.ps1'].map(file => `. ${quote(path.join(root, 'bin', file))}`),
    "$request=[Console]::In.ReadToEnd()|ConvertFrom-Json -AsHashtable -Depth 40",
    "$p=@{Route=$request.route;Method=$request.method;Parameters=$request.parameters}",
    "if($request.method -eq 'thread/start'){$p.AllowCreate=$true}",
    'Invoke-CodexAppServerRequest @p | ConvertTo-Json -Depth 100 -Compress',
  ].join('\n');
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command', script], {
    cwd: root, input: JSON.stringify({ route, method, parameters }), encoding: 'utf8',
    env: { ...cleanEnvironment(), COORD_NATIVE_CODEX_TOKEN: codexToken },
    timeout: 45000, maxBuffer: 5_000_000,
  });
  if (result.status !== 0) throw new Error(`Development Codex RPC failed: ${(result.stderr ?? '').replaceAll(codexToken, '<redacted>').slice(-1200)}`);
  return JSON.parse(result.stdout);
};
const observeListener = async (child, port, name) => {
  let ready = false;
  for (let attempt = 0; attempt < 100 && child.exitCode === null; attempt++) {
    const probe = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command',
      `@((Get-NetTCPConnection -State Listen -LocalPort ${port} -ErrorAction SilentlyContinue).OwningProcess) -contains ${child.pid} | ConvertTo-Json -Compress`],
    { encoding: 'utf8', timeout: 5000 });
    if (probe.status === 0 && probe.stdout.trim() === 'true') { ready = true; break; }
    await pause(200);
  }
  check(ready, `${name}: development child owns the selected native listener`);
};
const rememberChild = (name, child, server) => {
  let log = '';
  child.stdout.on('data', value => { log += value; });
  child.stderr.on('data', value => { log += value; });
  child.on('error', error => { log += `Process start error: ${error.code}`; });
  children.push({ name, child, server, log: () => log });
};

try {
  save();
  for (const name of ['a', 'b']) {
    const home = path.join(evidence, `home-${name}`);
    fs.mkdirSync(home);
    if (name === 'a' && codexExecutable) {
      const port = await freePort(), server = `ws://127.0.0.1:${port}`;
      const env = { ...cleanEnvironment(), CODEX_HOME: home };
      const child = spawn(codexExecutable, ['app-server', '--listen', server, '--ws-auth', 'capability-token',
        '--ws-token-sha256', crypto.createHash('sha256').update(codexToken).digest('hex')],
      { cwd: root, env, windowsHide: true });
      rememberChild(name, child, server);
      await observeListener(child, port, name);
      const route = { remote: server, remoteAuthTokenEnv: 'COORD_NATIVE_CODEX_TOKEN', codexHome: home,
        codexPath: codexExecutable, directory: root, nativeRead: true, experimentalQueue: true };
      const before = codexRequest(route, 'thread/list', { limit: 1 });
      check(Array.isArray(before.data) && before.data.length === 0, 'Codex: isolated app-server contains no existing native thread');
      const created = codexRequest(route, 'thread/start', { cwd: root, ephemeral: false });
      fs.writeFileSync(path.join(evidence, 'native-codex-creation.json'), JSON.stringify(created, null, 2));
      check(typeof created.thread?.id === 'string', 'Codex: exact native thread address returned by creation');
      report.codexNativeIdentity = { threadId: created.thread.id, sessionTreeId: created.thread.sessionId };
      addresses.push({ tool: 'codex', session: created.thread.id, route });
      save();
      continue;
    }
    const env = {
      ...cleanEnvironment(), OPENCODE_TEST_HOME: home,
      XDG_DATA_HOME: path.join(home, 'data'), XDG_CONFIG_HOME: path.join(home, 'config'),
      XDG_STATE_HOME: path.join(home, 'state'), XDG_CACHE_HOME: path.join(home, 'cache'),
      OPENCODE_SERVER_USERNAME: 'opencode', OPENCODE_SERVER_PASSWORD: password,
    };
    const paths = spawnSync(executable, ['debug', 'paths'], { cwd: root, env, encoding: 'utf8', timeout: 20000 });
    check(paths.status === 0 && ['data', 'config', 'state', 'cache', 'db'].every(key =>
      paths.stdout.split(/\r?\n/).some(line => line.startsWith(`${key} `) && line.includes(home))), `${name}: native storage/config paths are isolated`);
    const port = await freePort();
    const server = `http://127.0.0.1:${port}`;
    const child = spawn(executable, ['serve', '--hostname', '127.0.0.1', '--port', String(port)], { cwd: root, env, windowsHide: true });
    rememberChild(name, child, server);
    await observeListener(child, port, name);
    const sessions = asArray(await api(server, 'GET', '/session?limit=1'));
    check(sessions.length === 0, `${name}: new native database has no existing session`);
    const native = await api(server, 'POST', '/session', { title: `Disposable relay qualification ${name}`, location: { directory: root } });
    check(typeof native.id === 'string' && native.id.startsWith('ses_'), `${name}: exact native session address returned by creation`);
    addresses.push({ tool: 'opencode', session: native.id, route: { server, directory: root, username: 'opencode', passwordEnv: 'COORD_NATIVE_PASSWORD' } });
    save();
  }
  const [a, b] = addresses;
  const stateA = path.join(evidence, 'state-a'), stateB = path.join(evidence, 'state-b');
  relay(stateA, 'announce', { AddressJson: JSON.stringify(a), Label: 'planner' });
  relay(stateA, 'announce', { AddressJson: JSON.stringify(b), Label: 'worker' });
  relay(stateB, 'announce', { AddressJson: JSON.stringify(b), Label: 'worker' });
  const id = `native-${crypto.randomBytes(6).toString('hex')}`;
  relay(stateA, 'send', { To: 'worker', From: 'planner', MessageId: id, CorrelationId: id, Delivery: 'context', Text: 'Transport qualification assignment only. No model or filesystem work requested.' });
  const incoming = asArray(relay(stateB, 'receive', { To: 'worker' }));
  fs.writeFileSync(path.join(evidence, 'native-worker-inbox.json'), JSON.stringify(await api(b.route.server, 'GET', `/session/${b.session}/inbox`), null, 2));
  check(incoming.some(message => message.messageId === id), 'assignment is visible in the exact second native runtime and independent state');
  followup(stateA, 'arm', { Id: 'native', To: 'worker', From: 'planner', QuestionId: id, Delivery: 'context', Text: 'Bounded quiet follow-up.', MaxNudges: 1, ExpiresAt: new Date(Date.now() + 300000).toISOString() });
  const nudge = followup(stateA, 'once', { Id: 'native', ForceDue: true });
  check(nudge.attempts === 1, 'one explicit bounded follow-up reached the native destination');
  const received = asArray(relay(stateB, 'receive', { To: 'worker' }));
  const reminder = received.find(message => message.messageId === nudge.lastMessageId);
  check(reminder?.inReplyTo === id && reminder?.correlationId === id, 'native follow-up retains root context and saved return address');
  const answer = relay(stateB, 'reply', { ReceiptPath: reminder.receipt, From: 'worker', MessageId: `${id}-answer`,
    Delivery: a.tool === 'codex' ? 'active' : 'context', Text: 'Harness-driven native transport reply; no model-completion claim.' });
  fs.writeFileSync(path.join(evidence, 'reply-receipt.json'), JSON.stringify(answer, null, 2));
  check(['accepted', 'accepted-reconciled'].includes(answer.state), 'native reply transport confirms admission rather than only a matching target');
  check(answer.target.session === a.session && (answer.target.route.server ?? answer.target.route.remote) ===
    (a.route.server ?? a.route.remote), 'reply returns to the exact original native runtime/session');
  if (a.tool === 'codex') {
    fs.writeFileSync(path.join(evidence, 'codex-queue-after-reply.json'),
      JSON.stringify(codexRequest(a.route, 'thread/queue/list', { threadId: a.session, limit: 100 }), null, 2));
    fs.writeFileSync(path.join(evidence, 'codex-native-history-after-reply.json'),
      JSON.stringify(codexRequest(a.route, 'thread/items/list', { threadId: a.session, limit: 100, sortDirection: 'desc' }), null, 2));
  }
  const stopped = followup(stateA, 'once', { Id: 'native', ForceDue: true });
  check(stopped.state === 'reply-observed' && stopped.attempts === 1, 'native correlated reply stops follow-up without another nudge');
  const plannerInbox = a.tool === 'codex' ? codexRequest(a.route, 'thread/queue/list', { threadId: a.session, limit: 100 }) :
    await api(a.route.server, 'GET', `/session/${a.session}/inbox`);
  fs.writeFileSync(path.join(evidence, 'native-planner-inbox.json'), JSON.stringify(plannerInbox, null, 2));
  report.allPassed = true;
} catch (error) {
  report.allPassed = false;
  report.error = String(error.message).replaceAll(password, '<redacted>').replaceAll(codexToken, '<redacted>');
  process.exitCode = 1;
} finally {
  for (const item of children) {
    if (item.child.exitCode === null) {
      item.child.kill();
      await Promise.race([once(item.child, 'exit'), pause(5000)]);
    }
    fs.writeFileSync(path.join(evidence, `server-${item.name}.log`), item.log().replaceAll(password, '<redacted>').replaceAll(codexToken, '<redacted>'));
  }
  report.finishedAt = new Date().toISOString();
  report.developmentChildrenStopped = children.every(item => item.child.exitCode !== null || item.child.signalCode !== null);
  save();
}
console.log(JSON.stringify({ evidence: path.join(evidence, 'report.json'), allPassed: report.allPassed, checks: results, error: report.error, qualification: report.qualification, developmentChildrenStopped: report.developmentChildrenStopped }, null, 2));
