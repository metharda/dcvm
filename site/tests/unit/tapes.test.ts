import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { recordings } from '../../src/lib/recordings';

const repo = (path: string) => fileURLToPath(new URL(`../../../${path}`, import.meta.url));
const recorded = recordings.filter((r) => r.id !== 'agent-real');

function lines(path: string): string[] {
  return readFileSync(repo(path), 'utf8')
    .split('\n')
    .map((line) => line.trim())
    .flatMap((line) => {
      const source = line.match(/^Source (\S+)$/);
      return source ? lines(source[1]) : [line];
    });
}

function typedOnCamera(id: string): string[] {
  let hidden = false;
  const typed: string[] = [];
  for (const line of lines(`docs/demo/${id}.tape`)) {
    if (line === 'Hide') hidden = true;
    if (line === 'Show') hidden = false;
    const text = line.match(/^Type (["'`])(.*)\1$/)?.[2];
    if (text !== undefined && !hidden && !text.startsWith('#')) typed.push(text);
  }
  return typed;
}

describe('the tapes behind the recordings', () => {
  it('type every command listed beside a recording, in order and on camera', () => {
    for (const r of recorded) {
      const typed = typedOnCamera(r.id);
      let at = 0;
      for (const command of r.commands.map((c) => c.replace(/\s+#\s.*$/, ''))) {
        const found = typed.indexOf(command, at);
        expect(found, `${r.id}: "${command}" is not typed on camera after "${typed[at - 1] ?? ''}"`).toBeGreaterThanOrEqual(0);
        at = found + 1;
      }
    }
  });

  it('write the GIF for the README and the MP4 the site media is made from', () => {
    for (const r of recorded) {
      const outputs = lines(`docs/demo/${r.id}.tape`).filter((line) => line.startsWith('Output '));
      expect(outputs, r.id).toEqual([`Output docs/demo/${r.id}.gif`, `Output docs/demo/${r.id}.mp4`]);
    }
  });

  it('are all recorded by default by the demos workflow', () => {
    const workflow = readFileSync(repo('.github/workflows/demos.yml'), 'utf8');
    const defaults = workflow.match(/^\s+default: (.+)$/m)?.[1].split(' ') ?? [];
    expect(defaults.filter((t) => t !== 'hero-session').sort()).toEqual(recorded.map((r) => r.id).sort());
    expect(defaults.indexOf('hero-session')).toBe(defaults.indexOf('agent-loop') + 1);
    expect(workflow).toContain(`inputs.tapes || '${defaults.join(' ')}'`);
  });
});
