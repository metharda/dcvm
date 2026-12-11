const STEPS = [1, 2, 2.5, 5, 10];

const tidy = (n: number) => Number(n.toPrecision(12));

export function niceMax(v: number): number {
  if (!(v > 0)) return 1;
  const power = 10 ** Math.floor(Math.log10(v));
  return tidy(STEPS.find((s) => tidy(s * power) >= v)! * power);
}

export function ticks(max: number, count = 4): number[] {
  return Array.from({ length: count + 1 }, (_, i) => tidy((max * i) / count));
}

export function formatValue(v: number): string {
  return v < 100 ? v.toFixed(1) : Math.round(v).toLocaleString('en-US');
}

export function formatTick(t: number): string {
  return t.toLocaleString('en-US', { maximumFractionDigits: 3 });
}
