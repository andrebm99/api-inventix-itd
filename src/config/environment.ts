const JWT_SECRET_PLACEHOLDERS = [
  'dev-secret-change-in-production',
  'super-secret-change-in-production',
  'replace-with-at-least-32-random-characters',
];

function optionalString(value: unknown, fallback = ''): string {
  if (value === undefined || value === null) return fallback;
  if (typeof value !== 'string')
    throw new Error('Las variables de entorno deben ser texto');
  return value.trim();
}

function requiredString(config: Record<string, unknown>, key: string): string {
  const value = optionalString(config[key]);
  if (!value) {
    throw new Error(`${key} es obligatorio`);
  }
  return value;
}

function nonEmptyString(value: unknown, fallback: string, key: string): string {
  const normalized = optionalString(value, fallback);
  if (!normalized) throw new Error(`${key} no puede estar vacío`);
  return normalized;
}

export function validateEnvironment(
  config: Record<string, unknown>,
): Record<string, unknown> {
  const jwtSecret = requiredString(config, 'JWT_SECRET');
  if (jwtSecret.length < 32 || JWT_SECRET_PLACEHOLDERS.includes(jwtSecret)) {
    throw new Error(
      'JWT_SECRET debe ser un valor aleatorio de al menos 32 caracteres. Ejecuta npm run auth:secret',
    );
  }

  const jwtExpiresIn = optionalString(config.JWT_EXPIRES_IN, '1d');
  if (!/^\d+[smhd]$/.test(jwtExpiresIn)) {
    throw new Error('JWT_EXPIRES_IN debe usar el formato 30m, 12h o 1d');
  }

  const geminiTimeoutMs = Number(config.GEMINI_TIMEOUT_MS ?? 15_000);
  if (
    !Number.isInteger(geminiTimeoutMs) ||
    geminiTimeoutMs < 1_000 ||
    geminiTimeoutMs > 60_000
  ) {
    throw new Error('GEMINI_TIMEOUT_MS debe ser un entero entre 1000 y 60000');
  }

  return {
    ...config,
    JWT_SECRET: jwtSecret,
    JWT_EXPIRES_IN: jwtExpiresIn,
    JWT_ISSUER: nonEmptyString(config.JWT_ISSUER, 'inventix-api', 'JWT_ISSUER'),
    JWT_AUDIENCE: nonEmptyString(
      config.JWT_AUDIENCE,
      'inventix-frontend',
      'JWT_AUDIENCE',
    ),
    GEMINI_API_KEY: optionalString(config.GEMINI_API_KEY),
    GEMINI_MODEL: nonEmptyString(
      config.GEMINI_MODEL,
      'gemini-3.5-flash-lite',
      'GEMINI_MODEL',
    ),
    GEMINI_TIMEOUT_MS: geminiTimeoutMs,
  };
}
