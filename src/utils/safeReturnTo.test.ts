import { describe, it, expect } from 'vitest';
import { safeReturnTo } from './safeReturnTo';

describe('safeReturnTo', () => {
  it('keeps same-site paths', () => {
    expect(safeReturnTo('/notes?tab=shared', '/notes')).toBe('/notes?tab=shared');
  });

  it('falls back for missing, external and login values', () => {
    expect(safeReturnTo(null, '/notes')).toBe('/notes');
    expect(safeReturnTo('https://evil.example', '/notes')).toBe('/notes');
    expect(safeReturnTo('//evil.example', '/notes')).toBe('/notes');
    expect(safeReturnTo('/\\evil.example', '/notes')).toBe('/notes');
    expect(safeReturnTo('javascript:alert(1)', '/notes')).toBe('/notes');
    expect(safeReturnTo('/login', '/notes')).toBe('/notes');
  });
});
