import { describe, expect, it } from 'vitest';
import { buildTimeline, type Session } from '../../src/scripts/hero-terminal';
import placeholder from '../../src/data/hero-session.json';

const opts = { charMs: 35, jitterMs: 12, lineMs: 20, stepPauseMs: 700, waitMs: 1600, seed: 1 };
const session = (steps: Session['steps']): Session => ({ placeholder: true, title: 't', prompt: '$ ', steps });

describe('buildTimeline', () => {
  it('types a command one char per charMs, then prints its output after stepPauseMs', () => {
    const events = buildTimeline(session([{ cmd: 'ls', out: ['a'] }]), { ...opts, jitterMs: 0 });
    expect(events.map((e) => [e.kind, e.text])).toEqual([
      ['prompt', '$ '],
      ['char', 'l'],
      ['char', 's'],
      ['line', 'a'],
      ['end', '$ '],
    ]);
    const [prompt, l, s, a] = events;
    expect(l.at).toBeGreaterThanOrEqual(prompt.at);
    expect(s.at).toBe(l.at + 35);
    expect(a.at).toBe(s.at + 700);
  });

  it('is deterministic for a seed and jitters each char within jitterMs', () => {
    const steps = [{ cmd: 'dcvm list --json', out: [] }];
    const base = buildTimeline(session(steps), { ...opts, jitterMs: 0 });
    const one = buildTimeline(session(steps), opts);
    expect(buildTimeline(session(steps), opts)).toEqual(one);
    const other = buildTimeline(session(steps), { ...opts, seed: 2 });
    const chars = (events: typeof one) => events.filter((e) => e.kind === 'char').map((e) => e.at);
    expect(chars(other)).not.toEqual(chars(one));
    for (const events of [one, other]) {
      chars(events).forEach((at, i) => expect(Math.abs(at - chars(base)[i])).toBeLessThanOrEqual(12));
    }
  });

  it('shows a wait step as one wait event lasting waitMs', () => {
    const events = buildTimeline(session([{ wait: 'waiting for SSH (54 s, shortened)', out: ['{'] }]), opts);
    const waits = events.filter((e) => e.kind === 'wait');
    expect(waits).toEqual([{ at: 0, kind: 'wait', text: 'waiting for SSH (54 s, shortened)' }]);
    expect(events[1]).toEqual({ at: 1600, kind: 'line', text: '{' });
  });

  it('ends with an end event, in under 30 s for the hero session', () => {
    const events = buildTimeline(placeholder as Session, opts);
    expect(events.at(-1)?.kind).toBe('end');
    expect(events.at(-1)!.at).toBeLessThan(30_000);
    expect(events.filter((e) => e.kind === 'end')).toHaveLength(1);
  });

  it('emits one row event per transcript line, in order', () => {
    const s = placeholder as Session;
    const rows = buildTimeline(s, opts).filter((e) => e.kind !== 'char');
    const expected = s.steps.flatMap((step) =>
      'cmd' in step ? [s.prompt, ...step.out] : [step.wait, ...(step.out ?? [])],
    );
    expect(rows.map((e) => e.text)).toEqual([...expected, s.prompt]);
    const times = buildTimeline(s, opts).map((e) => e.at);
    expect(times).toEqual([...times].sort((x, y) => x - y));
  });
});
