import { readFileSync } from 'node:fs';

export function dcvmVersion(source: string, name = 'the dcvm script'): string {
  const match = source.match(/Version: (\d+\.\d+\.\d+(?:\.\d+)?)/);
  if (!match) throw new Error(`no Version: X.Y.Z in ${name}`);
  return match[1];
}

export function readDcvmVersion(file: string | URL): string {
  return dcvmVersion(readFileSync(file, 'utf8'), String(file));
}
