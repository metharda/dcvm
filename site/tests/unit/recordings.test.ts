import { describe, expect, it } from 'vitest';
import { findRecording, recordings } from '../../src/lib/recordings';

describe('recordings.json', () => {
  it('has the five use-case tabs in order, then the agent recordings without a tab', () => {
    expect(recordings.map((r) => [r.id, r.tab])).toEqual([
      ['agent-loop', 'Agents'],
      ['hero', 'Homelab'],
      ['backup', 'CTF & security'],
      ['users', 'Classrooms'],
      ['daily', 'Day to day'],
      ['agent-isolation', undefined],
      ['agent-ttl', undefined],
      ['agent-real', undefined],
    ]);
  });

  it('gives every recording a title, blurb, caption and 3 to 5 commands', () => {
    for (const r of recordings) {
      expect(r.title && r.blurb && r.caption, r.id).toBeTruthy();
      expect(r.commands.length, r.id).toBeGreaterThanOrEqual(3);
      expect(r.commands.length, r.id).toBeLessThanOrEqual(5);
      expect(r.blurb.split('`').length % 2, `${r.id}: unbalanced backticks`).toBe(1);
    }
  });

  it('finds a recording by id and names a missing one', () => {
    expect(findRecording('backup').tab).toBe('CTF & security');
    expect(() => findRecording('nope')).toThrow(/"nope"/);
  });
});
