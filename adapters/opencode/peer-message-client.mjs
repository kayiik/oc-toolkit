import { readFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import path from 'node:path';
import { execFile } from 'node:child_process';
import { nativeOrigin } from './shared-message-client.mjs';

const registration = new URL('./peer-message-registration.json', import.meta.url);
export async function callPeerTool({ operation, args, context, registrationURL = registration }) {
  const origin = nativeOrigin(context);
  if (typeof context.ask !== 'function') throw new Error('Native tool permission handling is unavailable.');
  const config = JSON.parse((await readFile(registrationURL, 'utf8')).replace(/^\uFEFF/, ''));
  if (config.schemaVersion === 2) {
    if (!['send_message','get_message_status'].includes(operation) || !path.isAbsolute(config.binaryPath ?? '') || !path.isAbsolute(config.configPath ?? '')) throw new Error('Invalid Rust peer registration.');
    const invoke = (mode, permissionBinding) => new Promise((resolve, reject) => {
      if (context.abort?.aborted) { reject(new Error('Native peer call cancelled.')); return; }
      const child = execFile(config.binaryPath, ['opencode-peer-worker',mode,'--profile',config.configPath], { timeout: 25000, maxBuffer: 65536, windowsHide: true, signal: context.abort }, (err, data) => {
        if (err) { reject(new Error('Peer call refused or outcome unknown. Inspect its receipt.')); return; }
        try { resolve(JSON.parse(data)); } catch { reject(new Error('Invalid peer receipt.')); }
      });
      child.stdin.on('error', () => {});
      child.stdin.end(JSON.stringify({ origin, args, permissionBinding }));
    });
    if (operation === 'get_message_status') return invoke('status');
    const pre = await invoke('inspect');
    if (!pre.needsPermission) return pre;
    const pattern = `${pre.target}:${pre.threadId}`;
    await context.ask({ permission:'peer-message_send_message', patterns:[pattern], always:[pattern], metadata:{target:pre.target,threadId:pre.threadId,workspace:pre.workspace} });
    return invoke('send', pre.permissionBinding);
  }
  if (config.schemaVersion !== 1 || !path.isAbsolute(config.adapterPath ?? '') || !path.isAbsolute(config.configPath ?? '')) throw new Error('Peer registration must name explicit installed absolute paths.');
  const profile = JSON.parse((await readFile(config.configPath, 'utf8')).replace(/^\uFEFF/, ''));
  const adapter = await import(pathToFileURL(config.adapterPath).href);
  return adapter.callPeer({ operation, args, origin, profile, abort: context.abort, requestPermission: value => context.ask(value) });
}
