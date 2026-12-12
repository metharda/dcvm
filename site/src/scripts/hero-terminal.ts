export type Step = { cmd: string; out: string[] } | { wait: string; out?: string[] };
export type Session = { placeholder: boolean; title: string; prompt: string; steps: Step[] };
export type Event = { at: number; kind: 'char' | 'line' | 'prompt' | 'wait' | 'end'; text: string };
export type Timing = { charMs: number; jitterMs: number; lineMs: number; stepPauseMs: number; waitMs: number; seed: number };

export const TIMING = { charMs: 35, jitterMs: 12, lineMs: 20, stepPauseMs: 700, waitMs: 1600 };
const LOOP_PAUSE_MS = 4000;

function mulberry32(seed: number) {
  return () => {
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export function buildTimeline(session: Session, o: Timing): Event[] {
  const random = mulberry32(o.seed);
  const events: Event[] = [];
  let t = 0;
  const print = (out: string[] = []) => {
    for (const text of out) {
      events.push({ at: t, kind: 'line', text });
      t += o.lineMs;
    }
  };
  for (const step of session.steps) {
    if ('cmd' in step) {
      events.push({ at: t, kind: 'prompt', text: session.prompt });
      t += o.stepPauseMs;
      [...step.cmd].forEach((text, i) => {
        events.push({ at: t + i * o.charMs + (random() * 2 - 1) * o.jitterMs, kind: 'char', text });
      });
      t += Math.max(step.cmd.length - 1, 0) * o.charMs + o.stepPauseMs;
      print(step.out);
    } else {
      events.push({ at: t, kind: 'wait', text: step.wait });
      t += o.waitMs;
      print(step.out);
    }
  }
  events.push({ at: t, kind: 'end', text: session.prompt });
  return events;
}

export function mountHero(root: HTMLElement, session: Session) {
  const source = root.querySelector<HTMLElement>('pre[data-transcript]')!;
  const screen = source.parentElement!;
  const view = source.cloneNode(true) as HTMLElement;
  view.removeAttribute('data-transcript');
  view.dataset.live = '';
  view.setAttribute('aria-hidden', 'true');
  source.after(view);
  root.dataset.playing = '';

  const rows = [...view.querySelectorAll<HTMLElement>('[data-row]')];
  const pauseButton = root.querySelector<HTMLButtonElement>('[data-pause]')!;
  const replayButton = root.querySelector<HTMLButtonElement>('[data-replay]')!;
  let events: Event[] = [];
  let next = 0;
  let shown = 0;
  let typing: HTMLElement | null = null;
  let start = 0;
  let elapsed = 0;
  let timer = 0;
  let running = false;
  let paused = false;

  const setCursor = (el: HTMLElement | null) => {
    typing?.classList.remove('cursor');
    typing = el;
    typing?.classList.add('cursor');
  };

  const reset = () => {
    events = buildTimeline(session, { ...TIMING, seed: Date.now() });
    next = shown = elapsed = 0;
    setCursor(null);
    for (const row of rows) {
      row.hidden = true;
      const cmd = row.querySelector<HTMLElement>('[data-cmd]');
      if (cmd) cmd.textContent = '';
    }
    screen.scrollTop = 0;
  };

  const apply = (event: Event) => {
    if (event.kind === 'char') {
      typing?.append(event.text);
      return;
    }
    const row = rows[shown++];
    if (!row) return;
    row.hidden = false;
    setCursor(row.querySelector<HTMLElement>('[data-cmd]'));
    screen.scrollTop = screen.scrollHeight;
  };

  const tick = () => {
    const now = performance.now() - start;
    while (next < events.length && events[next].at <= now) apply(events[next++]);
    const due = next < events.length ? events[next].at : events[events.length - 1].at + LOOP_PAUSE_MS;
    if (next === events.length && now >= due) {
      reset();
      start = performance.now();
      tick();
      return;
    }
    timer = window.setTimeout(tick, due - now);
  };

  const sync = () => {
    const go = !paused && !document.hidden;
    if (go && !running) {
      start = performance.now() - elapsed;
      tick();
    } else if (!go && running) {
      window.clearTimeout(timer);
      elapsed = performance.now() - start;
    }
    running = go;
  };

  const setPaused = (value: boolean) => {
    paused = value;
    pauseButton.setAttribute('aria-pressed', String(value));
    sync();
  };

  const controls = {
    pause: () => setPaused(true),
    play: () => setPaused(false),
    replay: () => {
      paused = true;
      sync();
      reset();
      setPaused(false);
    },
    stop: () => {
      paused = true;
      sync();
      document.removeEventListener('visibilitychange', sync);
      view.remove();
      delete root.dataset.playing;
      pauseButton.hidden = replayButton.hidden = true;
    },
  };

  pauseButton.addEventListener('click', () => (paused ? controls.play() : controls.pause()));
  replayButton.addEventListener('click', controls.replay);
  document.addEventListener('visibilitychange', sync);
  pauseButton.hidden = replayButton.hidden = false;
  reset();
  sync();
  return controls;
}
