for (const button of document.querySelectorAll<HTMLButtonElement>('[data-chart] .toggle')) {
  const table = document.getElementById(button.getAttribute('aria-controls')!)!;
  table.hidden = true;
  button.hidden = false;
  button.addEventListener('click', () => {
    const open = button.getAttribute('aria-expanded') !== 'true';
    button.setAttribute('aria-expanded', String(open));
    table.hidden = !open;
  });
}

for (const row of document.querySelectorAll<HTMLElement>('[data-chart] .row')) {
  const show = () => row.removeAttribute('data-dismissed');
  row.addEventListener('blur', show);
  row.addEventListener('pointerleave', show);
}

document.addEventListener('keydown', (e) => {
  if (e.key !== 'Escape') return;
  for (const row of document.querySelectorAll('[data-chart] .row:is(:hover, :focus)')) row.setAttribute('data-dismissed', '');
});
