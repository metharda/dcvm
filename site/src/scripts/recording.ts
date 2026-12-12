type State = { video: HTMLVideoElement; button: HTMLButtonElement; wanted: boolean; inView: boolean };

const states = new Map<Element, State>();
const motion = matchMedia('(prefers-reduced-motion: no-preference)');
const autoplay = motion.matches;

function sync(state: State) {
  const { video, button, wanted, inView } = state;
  if (wanted && inView) video.play().catch(() => {});
  else video.pause();
  button.querySelector('.word')!.textContent = wanted ? 'Pause' : 'Play';
  button.dataset.state = wanted ? 'playing' : 'paused';
}

motion.addEventListener('change', () => {
  if (motion.matches) return;
  for (const state of states.values()) {
    state.wanted = false;
    sync(state);
  }
});

const observer = new IntersectionObserver(
  (entries) => {
    for (const entry of entries) {
      const state = states.get(entry.target);
      if (!state) continue;
      state.inView = entry.isIntersecting;
      sync(state);
    }
  },
  { threshold: 0.5 },
);

document.querySelectorAll<HTMLElement>('[data-recording]').forEach((figure) => {
  const video = figure.querySelector('video')!;
  const button = figure.querySelector<HTMLButtonElement>('[data-toggle]')!;
  const last = video.querySelector('source:last-of-type');
  const state: State = { video, button, wanted: autoplay, inView: false };

  video.addEventListener(
    'error',
    (e) => {
      if (e.target !== video && e.target !== last) return;
      figure.dataset.failed = '';
      button.hidden = true;
      observer.unobserve(video);
      states.delete(video);
    },
    true,
  );
  button.addEventListener('click', () => {
    state.wanted = !state.wanted;
    sync(state);
  });
  video.controls = false;
  button.hidden = false;
  states.set(video, state);
  sync(state);
  observer.observe(video);
});
