import { readFileSync } from 'node:fs';

export function readDcvmVersion(filePath: string): string {
  const match = readFileSync(filePath, 'utf8').match(/Version: (\d+\.\d+\.\d+(?:\.\d+)?)/);
  if (!match) throw new Error(`no Version: X.Y.Z in ${filePath}`);
  return match[1];
}
