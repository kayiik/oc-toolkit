import { createHash } from 'node:crypto';
import { lstat, mkdir, writeFile, rename } from 'node:fs/promises';
import path from 'node:path';

export const messageHash = value => createHash('sha256').update(JSON.stringify(value)).digest('hex');

export async function safeDirectory(directory) {
  const full = path.resolve(directory);
  for (let current = full; ; current = path.dirname(current)) {
    try { if ((await lstat(current)).isSymbolicLink()) throw new Error('State directory cannot contain a symbolic link or junction.'); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    if (current === path.dirname(current)) break;
  }
  await mkdir(full, { recursive: true });
}

export async function writeAtomic(file, value) {
  const temp = `${file}.${process.pid}.tmp`;
  await writeFile(temp, JSON.stringify(value, null, 2), { flag: 'wx' });
  await rename(temp, file);
}
