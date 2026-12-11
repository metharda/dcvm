const KEYS: Record<string, (i: number, n: number) => number> = {
  ArrowRight: (i, n) => (i + 1) % n,
  ArrowLeft: (i, n) => (i - 1 + n) % n,
  Home: () => 0,
  End: (_, n) => n - 1,
};

function mount(root: HTMLElement) {
  const list = root.querySelector<HTMLElement>('[role="tablist"]');
  if (!list) return;
  const tabs = [...list.querySelectorAll<HTMLButtonElement>('[role="tab"]')];
  const panels = tabs.map((tab) => document.getElementById(tab.getAttribute('aria-controls')!)!);

  const select = (index: number, focus = false) => {
    tabs.forEach((tab, i) => {
      tab.setAttribute('aria-selected', String(i === index));
      tab.tabIndex = i === index ? 0 : -1;
      panels[i].hidden = i !== index;
    });
    if (focus) tabs[index].focus();
  };

  panels.forEach((panel, i) => {
    panel.setAttribute('role', 'tabpanel');
    panel.setAttribute('aria-labelledby', tabs[i].id);
    panel.tabIndex = 0;
  });
  list.addEventListener('click', (e) => {
    const index = tabs.indexOf((e.target as Element).closest<HTMLButtonElement>('[role="tab"]')!);
    if (index < 0) return;
    root.dataset.tabs = 'switched';
    select(index);
  });
  list.addEventListener('keydown', (e) => {
    const move = KEYS[e.key];
    if (!move) return;
    e.preventDefault();
    root.dataset.tabs = 'switched';
    select(move(tabs.indexOf(e.target as HTMLButtonElement), tabs.length), true);
  });
  select(0);
  list.hidden = false;
  root.dataset.tabs = 'ready';
}

document.querySelectorAll<HTMLElement>('[data-tabs]').forEach(mount);
