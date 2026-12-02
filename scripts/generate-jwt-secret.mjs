import { randomBytes } from 'node:crypto';
import { readFile, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

const envPath = fileURLToPath(new URL('../.env', import.meta.url));
const secret = randomBytes(48).toString('base64url');

let source = '';
try {
  source = await readFile(envPath, 'utf8');
} catch (error) {
  if (error?.code !== 'ENOENT') throw error;
}

const line = `JWT_SECRET="${secret}"`;
if (/^JWT_SECRET=.*$/m.test(source)) {
  source = source.replace(/^JWT_SECRET=.*$/m, line);
} else {
  source = `${source.trimEnd()}\n${line}\n`;
}

await writeFile(envPath, source, { encoding: 'utf8', mode: 0o600 });
console.log('JWT_SECRET generado y guardado en .env (el valor no se muestra).');
