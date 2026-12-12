const RESET_MS = 2000;

function bind(button: HTMLButtonElement) {
  const status = button.parentElement?.querySelector<HTMLElement>('[aria-live]');
  let timer: number | undefined;

  const show = (state: 'copied' | 'failed', message: string) => {
    window.clearTimeout(timer);
    delete button.dataset.copied;
    delete button.dataset.failed;
    button.dataset[state] = '';
    if (status) status.textContent = message;
    timer = window.setTimeout(() => {
      delete button.dataset[state];
      if (status) status.textContent = '';
    }, RESET_MS);
  };

  button.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(button.dataset.copy ?? '');
      show('copied', 'Copied');
    } catch {
      show('failed', 'Your browser blocked copying. Select the command and copy it.');
    }
  });
  button.hidden = false;
}

if (navigator.clipboard) {
  document.querySelectorAll<HTMLButtonElement>('button[data-copy]').forEach(bind);
}
