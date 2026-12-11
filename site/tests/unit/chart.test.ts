import { describe, expect, it } from 'vitest';
import { formatTick, formatValue, niceMax, ticks } from '../../src/lib/chart';

describe('niceMax', () => {
  it('rounds up to 1, 2, 2.5 or 5 times a power of ten', () => {
    expect(niceMax(43)).toBe(50);
    expect(niceMax(0.8)).toBe(1);
    expect(niceMax(21)).toBe(25);
    expect(niceMax(17)).toBe(20);
    expect(niceMax(100)).toBe(100);
    expect(niceMax(101)).toBe(200);
    expect(niceMax(0.003)).toBe(0.005);
  });

  it('gives 1 for nothing to show', () => {
    expect(niceMax(0)).toBe(1);
  });
});

describe('ticks', () => {
  it('splits the axis into equal steps from 0', () => {
    expect(ticks(50)).toEqual([0, 12.5, 25, 37.5, 50]);
    expect(ticks(1, 2)).toEqual([0, 0.5, 1]);
    expect(ticks(0.3, 3)).toEqual([0, 0.1, 0.2, 0.3]);
  });
});

describe('formatValue', () => {
  it('keeps one decimal below 100 and none above', () => {
    expect(formatValue(41.25)).toBe('41.3');
    expect(formatValue(3)).toBe('3.0');
    expect(formatValue(212.4)).toBe('212');
    expect(formatValue(1234.5)).toBe('1,235');
  });
});

describe('formatTick', () => {
  it('writes axis steps exactly', () => {
    expect(ticks(1).map(formatTick)).toEqual(['0', '0.25', '0.5', '0.75', '1']);
    expect(ticks(5000).map(formatTick)).toEqual(['0', '1,250', '2,500', '3,750', '5,000']);
  });
});
