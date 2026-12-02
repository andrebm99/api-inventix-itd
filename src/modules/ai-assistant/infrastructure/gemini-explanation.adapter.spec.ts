import { ConfigService } from '@nestjs/config';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { ReplenishmentExplanationInput } from '../domain/explanation.port.js';
import { GeminiExplanationAdapter } from './gemini-explanation.adapter.js';

const geminiMock = vi.hoisted(() => ({
  create: vi.fn(),
  constructor: vi.fn(),
}));

vi.mock('@google/genai', () => ({
  GoogleGenAI: class {
    interactions = { create: geminiMock.create };
    constructor(options: unknown) {
      geminiMock.constructor(options);
    }
  },
}));

const input: ReplenishmentExplanationInput = {
  productoNombre: 'Leche entera',
  sku: 'LEC-001',
  sucursalNombre: 'Sucursal Centro',
  claseAbc: 'A',
  stockActual: 4,
  demandaDiariaPromedio: 2,
  diasCoberturaActual: 2,
  puntoReorden: 12,
  stockSeguridad: 4,
  cantidadSugerida: 20,
  proveedorNombre: 'Proveedor Demo',
  leadTimeDias: 3,
  costoUnitarioReferencia: 3.5,
};

function configuredAdapter() {
  return new GeminiExplanationAdapter(
    new ConfigService({
      GEMINI_API_KEY: 'test-api-key',
      GEMINI_MODEL: 'gemini-test-model',
      GEMINI_TIMEOUT_MS: 2500,
    }),
  );
}

describe('GeminiExplanationAdapter', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('uses the heuristic provider without an API key', async () => {
    const adapter = new GeminiExplanationAdapter(new ConfigService({}));

    expect(adapter.getStatus()).toEqual({
      configured: false,
      provider: 'heuristic',
      model: null,
    });
    const result = await adapter.generateReplenishmentExplanation(input);
    expect(result.provider).toBe('heuristic');
    expect(result.explanation).toContain('Leche entera');
    expect(result.explanation).toContain('20 unidades');
    expect(geminiMock.constructor).not.toHaveBeenCalled();
    expect(geminiMock.create).not.toHaveBeenCalled();
  });

  it('reports a missing API key without making a remote request', async () => {
    const adapter = new GeminiExplanationAdapter(new ConfigService({}));

    await expect(adapter.testConnection()).resolves.toEqual({
      configured: false,
      provider: 'heuristic',
      model: null,
      ok: false,
      latencyMs: null,
      message: 'GEMINI_API_KEY no está configurada en el backend',
    });
    expect(geminiMock.create).not.toHaveBeenCalled();
  });

  it('calls the configured Gemini model and returns its explanation', async () => {
    geminiMock.create.mockResolvedValue({
      output_text: 'Conviene reponer por bajo stock.',
    });
    const adapter = configuredAdapter();

    const result = await adapter.generateReplenishmentExplanation(input);

    expect(geminiMock.constructor).toHaveBeenCalledWith({
      apiKey: 'test-api-key',
    });
    expect(geminiMock.create).toHaveBeenCalledWith(
      expect.objectContaining({
        model: 'gemini-test-model',
        store: false,
        automatic_continuation: false,
        input: JSON.stringify(input),
      }),
      { timeout_ms: 2500 },
    );
    expect(result).toEqual({
      explanation: 'Conviene reponer por bajo stock.',
      provider: 'gemini',
    });
  });

  it('falls back to the heuristic explanation when Gemini fails or returns no text', async () => {
    const adapter = configuredAdapter();
    geminiMock.create.mockRejectedValueOnce(new Error('network unavailable'));
    await expect(
      adapter.generateReplenishmentExplanation(input),
    ).resolves.toMatchObject({
      provider: 'heuristic',
    });

    geminiMock.create.mockResolvedValueOnce({ output_text: '   ' });
    await expect(
      adapter.generateReplenishmentExplanation(input),
    ).resolves.toMatchObject({
      provider: 'heuristic',
    });
  });

  it('performs a minimal real-provider health request through the mocked SDK', async () => {
    geminiMock.create.mockResolvedValue({ output_text: 'OK' });
    const adapter = configuredAdapter();

    const result = await adapter.testConnection();

    expect(result).toMatchObject({
      configured: true,
      provider: 'gemini',
      model: 'gemini-test-model',
      ok: true,
      message: 'Conexión real con Gemini verificada',
    });
    expect(result.latencyMs).toEqual(expect.any(Number));
    expect(geminiMock.create).toHaveBeenCalledWith(
      expect.objectContaining({
        input: 'Responde únicamente con la palabra OK.',
      }),
      { timeout_ms: 2500 },
    );
  });

  it('returns a safe diagnostic when the provider health request fails', async () => {
    geminiMock.create.mockRejectedValue(
      new Error('invalid API key: secret-details'),
    );
    const adapter = configuredAdapter();

    const result = await adapter.testConnection();

    expect(result.ok).toBe(false);
    expect(result.message).not.toContain('secret-details');
    expect(result.message).toContain('revisa la clave');
  });
});
