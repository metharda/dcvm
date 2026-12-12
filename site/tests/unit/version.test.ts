import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { readDcvmVersion } from '../../src/lib/version';

describe('readDcvmVersion', () => {
  it('returns the version declared in the dcvm script', () => {
    const script = new URL('../../../dcvm', import.meta.url);
    const expected = readFileSync(script, 'utf8').match(/Version: (\d+\.\d+\.\d+(\.\d+)?)/)![1];
    expect(readDcvmVersion(script)).toBe(expected);
  });

  it('throws when the file has no Version line', () => {
    const file = join(mkdtempSync(join(tmpdir(), 'dcvm-version-')), 'dcvm');
    writeFileSync(file, '#!/bin/bash\necho hello\n');
    expect(() => readDcvmVersion(file)).toThrow(/no Version/);
  });
});
