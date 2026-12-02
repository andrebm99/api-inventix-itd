import { describe, expect, it, vi } from 'vitest';
import type { TenantContext } from '../../core/types/auth.types.js';
import { AiAssistantService } from './ai-assistant.service.js';

describe('AiAssistantService.runAnalysis', () => {
  it('executes each calculation procedure as one MySQL statement', async () => {
    const prisma = {
      producto: { findMany: vi.fn().mockResolvedValue([{}]) },
      venta: { findMany: vi.fn().mockResolvedValue([]) },
      cierre_inventario_periodo: { findMany: vi.fn().mockResolvedValue([]) },
      clasificacion_abc: { findMany: vi.fn().mockResolvedValue([]) },
      politica_reposicion: { findMany: vi.fn().mockResolvedValue([]) },
      sucursal: { findMany: vi.fn().mockResolvedValue([]) },
      $executeRawUnsafe: vi.fn(),
      $queryRawUnsafe: vi.fn().mockResolvedValue([]),
    };
    const explanationGenerator = {
      getStatus: vi.fn().mockReturnValue({
        configured: true,
        provider: 'gemini',
        model: 'gemini-test',
      }),
      testConnection: vi.fn(),
      generateReplenishmentExplanation: vi.fn(),
    };
    const service = new AiAssistantService(
      prisma as never,
      {} as never,
      explanationGenerator,
    );
    const tenant: TenantContext = {
      negocioId: 'business-1',
      usuarioId: 'user-1',
      rol: { id: 'role-1', nombre: 'PROPIETARIO', nivelJerarquia: 100 },
      permisos: ['ia:decide'],
      config: null,
    };

    const result = await service.runAnalysis(tenant, {});

    expect(prisma.$executeRawUnsafe).not.toHaveBeenCalled();
    expect(prisma.$queryRawUnsafe).toHaveBeenNthCalledWith(
      1,
      'CALL sp_calcular_clasificacion_abc(?, ?, ?, @tot, @ca, @cb, @cc, @val);',
      'business-1',
      30,
      null,
    );
    expect(prisma.$queryRawUnsafe).toHaveBeenNthCalledWith(
      2,
      'CALL sp_calcular_politicas_reposicion_rop(?, ?, ?, ?, @pol, @dem, @reord, @prom);',
      'business-1',
      null,
      30,
      14,
    );
    expect(result).toEqual({
      clasificacionesAbcActualizadas: 0,
      politicasActualizadas: 0,
      recomendacionesGeneradas: [],
      proveedorExplicaciones: {
        configured: true,
        provider: 'gemini',
        model: 'gemini-test',
      },
    });
  });
});
