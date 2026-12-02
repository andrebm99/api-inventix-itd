import { describe, expect, it } from 'vitest';
import { validateEnvironment } from './environment.js';

describe('validateEnvironment', () => {
  it('normalizes secure JWT and Gemini defaults', () => {
    const config = validateEnvironment({ JWT_SECRET: 'a'.repeat(48) });

    expect(config.JWT_EXPIRES_IN).toBe('1d');
    expect(config.JWT_ISSUER).toBe('inventix-api');
    expect(config.JWT_AUDIENCE).toBe('inventix-frontend');
    expect(config.GEMINI_MODEL).toBe('gemini-3.5-flash-lite');
    expect(config.GEMINI_TIMEOUT_MS).toBe(15_000);
  });

  it('rejects an insecure or known JWT secret', () => {
    expect(() => validateEnvironment({})).toThrow(/JWT_SECRET/);
    expect(() =>
      validateEnvironment({ JWT_SECRET: 'super-secret-change-in-production' }),
    ).toThrow(/JWT_SECRET/);
    expect(() => validateEnvironment({ JWT_SECRET: 'short' })).toThrow(
      /JWT_SECRET/,
    );
  });

  it('rejects invalid expiration and Gemini timeout values', () => {
    expect(() =>
      validateEnvironment({
        JWT_SECRET: 'a'.repeat(48),
        JWT_EXPIRES_IN: 'tomorrow',
      }),
    ).toThrow(/JWT_EXPIRES_IN/);
    expect(() =>
      validateEnvironment({
        JWT_SECRET: 'a'.repeat(48),
        GEMINI_TIMEOUT_MS: '100',
      }),
    ).toThrow(/GEMINI_TIMEOUT_MS/);
  });

  it('keeps explicit valid provider settings and trims strings', () => {
    const config = validateEnvironment({
      JWT_SECRET: 'a'.repeat(48),
      JWT_ISSUER: ' custom-api ',
      JWT_AUDIENCE: ' custom-client ',
      GEMINI_API_KEY: ' test-key ',
      GEMINI_MODEL: ' gemini-test ',
      GEMINI_TIMEOUT_MS: '2500',
    });

    expect(config.JWT_ISSUER).toBe('custom-api');
    expect(config.JWT_AUDIENCE).toBe('custom-client');
    expect(config.GEMINI_API_KEY).toBe('test-key');
    expect(config.GEMINI_MODEL).toBe('gemini-test');
    expect(config.GEMINI_TIMEOUT_MS).toBe(2500);
  });

  it.each(['JWT_ISSUER', 'JWT_AUDIENCE', 'GEMINI_MODEL'])(
    'rejects an explicitly empty %s',
    (key) => {
      expect(() =>
        validateEnvironment({ JWT_SECRET: 'a'.repeat(48), [key]: '   ' }),
      ).toThrow(key);
    },
  );

  it('rejects non-text values for text settings', () => {
    expect(() =>
      validateEnvironment({
        JWT_SECRET: 'a'.repeat(48),
        JWT_ISSUER: { invalid: true },
      }),
    ).toThrow(/variables de entorno deben ser texto/);
  });
});
