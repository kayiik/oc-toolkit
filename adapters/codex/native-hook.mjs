import { readFile } from 'node:fs/promises';
import { handleNativeEvent } from './hook-peer.mjs';

try {
  if (process.argv.length !== 3) throw new Error('An explicit reviewed profile path is required.');
  process.stdin.setEncoding('utf8');
  let input = '';
  for await (const chunk of process.stdin) {
    input += chunk;
    if (Buffer.byteLength(input) > 131072) throw new Error('Native hook input exceeds its bound.');
  }
  const profile = JSON.parse((await readFile(process.argv[2], 'utf8')).replace(/^\uFEFF/, ''));
  const result = await handleNativeEvent(JSON.parse(input), profile);
  process.stdout.write(JSON.stringify(result) + '\n');
} catch {
  // Never print native tool input, credentials, request URLs or raw exceptions.
  process.stdout.write(JSON.stringify({ systemMessage: 'Toolkit peer hook refused or could not finish this request. Inspect the configured local receipt; never resend an uncertain message with a new identity.' }) + '\n');
  process.exitCode = 1;
}
