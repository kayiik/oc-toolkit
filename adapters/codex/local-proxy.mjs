import { spawn } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import path from 'node:path';

// The supported CLI proxy tunnels raw WebSocket bytes to the existing daemon.
// It does not translate JSON lines. Never start/resume a daemon or guess a socket.
export async function createLocalProxy({ codexPath, workspace, spawnProcess = spawn, timeoutMs = 10000 }) {
  if (!path.isAbsolute(codexPath) || !path.isAbsolute(workspace)) throw new Error('Codex executable and workspace must be explicitly configured absolute paths.');
  const env = {};
  for (const key of ['PATH', 'Path', 'SystemRoot', 'WINDIR', 'TEMP', 'TMP', 'USERPROFILE', 'HOME', 'APPDATA', 'LOCALAPPDATA', 'COMSPEC', 'PATHEXT', 'CODEX_HOME']) if (process.env[key]) env[key] = process.env[key];
  const child = spawnProcess(codexPath, ['app-server', 'proxy'], { cwd: workspace, env, windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'] });
  const pending = new Map(); let nextId = 0, buffer = Buffer.alloc(0), fragments = null, closed = false, upgraded = false;
  const maxBytes = 1048576;
  const key = randomBytes(16).toString('base64');
  const expectedAccept = createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
  let exited, readyResolve, readyReject;
  const exit = new Promise(resolve => { exited = resolve; });
  const ready = new Promise((resolve, reject) => { readyResolve = resolve; readyReject = reject; });
  const upgradeTimer = setTimeout(stop, timeoutMs);
  function frame(opcode, value) {
    const payload = Buffer.isBuffer(value) ? value : Buffer.from(value);
    if (payload.length > maxBytes) throw new Error('Codex proxy request exceeds its bound.');
    const lengthBytes = payload.length < 126 ? 0 : payload.length <= 65535 ? 2 : 8;
    const header = Buffer.alloc(2 + lengthBytes + 4), mask = randomBytes(4);
    header[0] = 0x80 | opcode; header[1] = 0x80 | (lengthBytes === 0 ? payload.length : lengthBytes === 2 ? 126 : 127);
    if (lengthBytes === 2) header.writeUInt16BE(payload.length, 2);
    if (lengthBytes === 8) header.writeBigUInt64BE(BigInt(payload.length), 2);
    mask.copy(header, 2 + lengthBytes);
    const body = Buffer.from(payload); for (let i = 0; i < body.length; i++) body[i] ^= mask[i % 4];
    return Buffer.concat([header, body]);
  }
  function stop() {
    if (closed) return;
    closed = true; clearTimeout(upgradeTimer);
    readyReject(new Error('Codex proxy WebSocket connection is unavailable or unsupported.'));
    for (const entry of pending.values()) { clearTimeout(entry.timer); entry.reject(new Error('Codex proxy is unavailable or its response is uncertain.')); }
    pending.clear(); child.stdin.end(); child.kill();
  }
  function send(value) { if (closed) throw new Error('Codex proxy is closed.'); child.stdin.write(frame(1, JSON.stringify(value))); }
  function receive(payload) {
    let message;
    try { message = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(payload)); } catch { stop(); return; }
    if (!message || typeof message !== 'object' || Array.isArray(message)) { stop(); return; }
    const entry = pending.get(message.id);
    if (!entry) return;
    clearTimeout(entry.timer); pending.delete(message.id);
    if (message.error) entry.reject(new Error('Codex rejected or does not support the requested queue operation.'));
    else if (!Object.hasOwn(message, 'result')) entry.reject(new Error('Unsupported Codex response.'));
    else entry.resolve(message.result);
  }
  function receiveFrames() {
    while (!closed && buffer.length >= 2) {
      const flags = buffer[0], fin = !!(flags & 0x80), opcode = flags & 15;
      if ((flags & 0x70) || (buffer[1] & 0x80)) { stop(); return; }
      let length = buffer[1] & 127, header = 2;
      if (length === 126) { if (buffer.length < 4) return; length = buffer.readUInt16BE(2); header = 4; if (length < 126) { stop(); return; } }
      else if (length === 127) {
        if (buffer.length < 10) return;
        const large = buffer.readBigUInt64BE(2);
        if (large > BigInt(maxBytes) || large <= 65535n) { stop(); return; }
        length = Number(large); header = 10;
      }
      if (length > maxBytes || buffer.length > maxBytes + 16384) { stop(); return; }
      if (buffer.length < header + length) return;
      const payload = buffer.subarray(header, header + length); buffer = buffer.subarray(header + length);
      if (opcode >= 8) {
        if (!fin || length > 125) { stop(); return; }
        if (opcode === 8) { stop(); return; }
        if (opcode === 9) { child.stdin.write(frame(10, payload)); continue; }
        if (opcode === 10) continue;
        stop(); return;
      }
      if (opcode === 1) {
        if (fragments) { stop(); return; }
        if (fin) receive(payload); else fragments = Buffer.from(payload);
      } else if (opcode === 0) {
        if (!fragments || fragments.length + length > maxBytes) { stop(); return; }
        fragments = Buffer.concat([fragments, payload]);
        if (fin) { const complete = fragments; fragments = null; receive(complete); }
      } else { stop(); return; }
    }
  }
  child.stderr.resume(); child.stdin.on('error', stop); child.on('error', stop);
  child.on('close', () => { stop(); exited(); });
  child.stdout.on('data', chunk => {
    if (closed) return;
    buffer = Buffer.concat([buffer, Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)]);
    if (!upgraded) {
      const end = buffer.indexOf('\r\n\r\n');
      if (end < 0) { if (buffer.length > 16384) stop(); return; }
      if (end > 16384) { stop(); return; }
      const lines = buffer.subarray(0, end).toString('ascii').split('\r\n'), headers = new Map();
      for (const line of lines.slice(1)) {
        const colon = line.indexOf(':'); if (colon < 1) { stop(); return; }
        const name = line.slice(0, colon).toLowerCase(); if (headers.has(name)) { stop(); return; }
        headers.set(name, line.slice(colon + 1).trim());
      }
      if (!/^HTTP\/1\.[01] 101\b/.test(lines[0]) || headers.get('upgrade')?.toLowerCase() !== 'websocket' || !headers.get('connection')?.toLowerCase().split(/\s*,\s*/).includes('upgrade') || headers.get('sec-websocket-accept') !== expectedAccept || headers.has('sec-websocket-extensions') || headers.has('sec-websocket-protocol')) { stop(); return; }
      buffer = buffer.subarray(end + 4); upgraded = true; clearTimeout(upgradeTimer); readyResolve();
    }
    receiveFrames();
  });
  function call(method, params) {
    if (closed) return Promise.reject(new Error('Codex proxy is closed.'));
    const id = ++nextId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(stop, timeoutMs); pending.set(id, { resolve, reject, timer });
      try { send({ jsonrpc: '2.0', id, method, params }); } catch { stop(); }
    });
  }
  async function close() {
    stop(); let timer;
    try { await Promise.race([exit, new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('Owned Codex proxy did not close within its cleanup bound.')), 3000); })]); }
    finally { clearTimeout(timer); }
  }
  try {
    child.stdin.write(`GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n\r\n`);
    await ready;
    await call('initialize', { clientInfo: { name: 'coordination-toolkit', version: '0.1.0' }, capabilities: { experimentalApi: true } });
    send({ jsonrpc: '2.0', method: 'initialized' });
    return {
      readThread: threadId => call('thread/read', { threadId, includeTurns: false }),
      addQueue: params => call('thread/queue/add', params),
      listQueue: params => call('thread/queue/list', params),
      close,
    };
  } catch (error) { await close(); throw error; }
}
