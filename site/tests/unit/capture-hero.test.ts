import { execFileSync } from 'node:child_process';
import { appendFileSync, cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it } from 'vitest';
import { buildTimeline, TIMING, type Session } from '../../src/scripts/hero-terminal';

const script = fileURLToPath(new URL('../../../docs/demo/capture-hero.sh', import.meta.url));
const fixture = fileURLToPath(new URL('../fixtures/hero-capture', import.meta.url));
const temps: string[] = [];

function temp() {
  const dir = mkdtempSync(join(tmpdir(), 'hero-capture-'));
  temps.push(dir);
  return dir;
}

function build(folder: string, env: Record<string, string> = {}) {
  return execFileSync('bash', [script, '--build', folder], {
    encoding: 'utf8',
    env: { ...process.env, HOME: temp(), DCVM_PASSWORD: 'not-in-the-capture', ...env },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
}

function copy() {
  const dir = temp();
  cpSync(fixture, dir, { recursive: true });
  return dir;
}

afterEach(() => {
  for (const dir of temps.splice(0)) rmSync(dir, { recursive: true, force: true });
});

describe('capture-hero.sh --build', () => {
  const session = JSON.parse(build(fixture)) as Session;

  it('prints a real session for the agent user', () => {
    expect(session.placeholder).toBe(false);
    expect(session.title).toBe('agent@lab');
    expect(session.prompt).toBe('agent@lab$ ');
  });

  it('keeps every command and its output in order, with the shell status after exec', () => {
    const cmds = session.steps.flatMap((s) => ('cmd' in s ? [s.cmd] : []));
    expect(cmds).toEqual([
      'dcvm create vm1 -k make --ttl 2h --wait --json | jq',
      'dcvm wait vm1',
      'dcvm cp ./project vm1:/home/ubuntu/project',
      "dcvm exec vm1 -- 'cd project && make test'",
      'echo $?',
      'dcvm delete vm1 --yes',
    ]);
    const echo = session.steps.find((s) => 'cmd' in s && s.cmd === 'echo $?');
    expect(echo?.out).toEqual(['0']);
  });

  it('cuts the longest silence of create and wait into a labelled wait line', () => {
    const waits = session.steps.flatMap((s) => ('wait' in s ? [s.wait] : []));
    expect(waits).toEqual(['waiting for SSH (54 s, shortened)', 'waiting for first-boot setup (38 s, shortened)']);
    const [create, wait] = session.steps;
    expect('cmd' in create && create.out.at(-1)).toMatch(/SSH +waiting for vm1/);
    expect('wait' in wait && wait.out?.slice(1, 3)).toEqual(['{', '  "api": 1,']);
  });

  it('shows lines as a terminal would: no colour codes, the last of overwritten text', () => {
    const lines = session.steps.flatMap((s) => s.out ?? []);
    expect(lines.join('\n')).not.toMatch(/[\x1b\r]/);
    expect(lines).toContain('  ✓ Image        ubuntu-24.04-server-cloudimg-amd64.img');
    expect(lines).not.toContain('  … SSH          waiting');
  });

  it('plays in the hero terminal in under 30 s', () => {
    const events = buildTimeline(session, { ...TIMING, seed: 1 });
    expect(events.at(-1)?.kind).toBe('end');
    expect(events.at(-1)!.at).toBeLessThan(30_000);
  });

  it('prints nothing when a step failed', () => {
    const dir = copy();
    writeFileSync(join(dir, '3.rc'), '2\n');
    expect(() => build(dir)).toThrow(/step 3 .* exited 2/);
  });

  it('prints nothing when a step is missing', () => {
    const dir = copy();
    for (const ext of ['cmd', 'out', 'rc', 'end']) rmSync(join(dir, `5.${ext}`));
    expect(() => build(dir)).toThrow(/the capture has steps .*, not /);
  });

  it('prints nothing when the VM password shows in the output', () => {
    expect(() => build(fixture, { DCVM_PASSWORD: 'drops punctuation' })).toThrow(/password shows/);
  });

  it('finds the password in raw output that a terminal would overwrite', () => {
    const dir = copy();
    appendFileSync(join(dir, '2.out'), '900\ts3cret-pw\rdone\n');
    expect(() => build(dir, { DCVM_PASSWORD: 's3cret-pw' })).toThrow(/password shows in the capture \(2\.out\)/);
  });

  it('checks against ~/.demo-pass too, and needs some password to check', () => {
    const home = temp();
    writeFileSync(join(home, '.demo-pass'), 'drops punctuation\n');
    expect(() => build(fixture, { HOME: home, DCVM_PASSWORD: '' })).toThrow(/password shows/);
    mkdirSync(join(home, 'empty'));
    expect(() => build(fixture, { HOME: join(home, 'empty'), DCVM_PASSWORD: '' })).toThrow(/no VM password/);
  });
});
