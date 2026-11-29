import { readFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import path from 'node:path';
import { nativeOrigin } from './shared-message-client.mjs';

const registration = new URL('./peer-message-registration.json', import.meta.url);
export async function callPeerTool({ operation, args, context, registrationURL = registration }) {
  const origin = nativeOrigin(context);
  if (typeof context.ask !== 'function') throw new Error('Native tool permission handling is unavailable.');
  const config = JSON.parse((await readFile(registrationURL, 'utf8')).replace(/^\uFEFF/, ''));
  if (config.schemaVersion !== 1 || !path.isAbsolute(config.adapterPath ?? '') || !path.isAbsolute(config.configPath ?? '')) throw new Error('Peer registration must name explicit installed absolute paths.');
  const profile = JSON.parse((await readFile(config.configPath, 'utf8')).replace(/^\uFEFF/, ''));
  const adapter = await import(pathToFileURL(config.adapterPath).href);
  return adapter.callPeer({ operation, args, origin, profile, abort: context.abort, requestPermission: value => context.ask(value) });
}
