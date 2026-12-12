import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { parseExitCodes } from '../../src/lib/agents-md';

const rows = parseExitCodes(readFileSync(new URL('../../../lib/agents.md', import.meta.url), 'utf8'));
const row = (status: number) => rows.find((r) => r.status === status)!;

describe('parseExitCodes on lib/agents.md', () => {
  it('reads every status of the block, in order', () => {
    expect(rows.map((r) => r.status)).toEqual([0, 1, 2, 69, 70, 75, 77, 130]);
  });

  it('collects the codes of every bracket group of a status, in order', () => {
    expect(row(0).codes).toEqual([]);
    expect(row(1).codes).toEqual(['not-found', 'exists', 'failed']);
    expect(row(70).codes).toEqual(['service-unavailable', 'internal', 'version-mismatch']);
    expect(row(77).codes).toEqual(['denied', 'quota-exceeded']);
  });

  it('joins a meaning spread over several lines and leaves the codes out of it', () => {
    expect(row(0).meaning).toBe('success');
    expect(row(2).meaning).toBe('bad argument or usage: fix the command');
    expect(row(70).meaning).toBe("the dcvm service isn't running or failed, or is another version");
    expect(row(75).meaning).toBe(
      'busy: another command holds the VM, another create is claiming the same --ip, or too many of your commands or relays are running; retry later',
    );
    for (const r of rows) expect(r.meaning).not.toMatch(/[[\]]|\s{2}/);
  });

  it('stops at the end of the indented block', () => {
    expect(row(130)).toEqual({ status: 130, meaning: 'interrupted', codes: ['interrupted'] });
    expect(rows.some((r) => r.meaning.includes('255'))).toBe(false);
  });
});

describe('parseExitCodes on other input', () => {
  it('ignores indented blocks outside the Exit codes section', () => {
    const md = ['## Before', '', '    3    not a status', '', '## Exit codes', '', '    0    ok', '', '## After', '', '    4    nor this'];
    expect(parseExitCodes(md.join('\n'))).toEqual([{ status: 0, meaning: 'ok', codes: [] }]);
  });

  it('throws when there is no Exit codes table to read', () => {
    expect(() => parseExitCodes('# dcvm\n\nnothing here\n')).toThrow(/Exit codes/);
    expect(() => parseExitCodes('## Exit codes\n\nprose only\n')).toThrow(/Exit codes/);
  });
});
