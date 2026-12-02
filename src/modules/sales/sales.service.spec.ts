import { almacen_tipo, producto_lote_estado } from '@prisma/client';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { SalesService } from './sales.service.js';

function createSubject() {
  const prisma = {
    almacen: { findFirst: vi.fn() },
    stock_almacen: { findMany: vi.fn() },
    venta: { findUniqueOrThrow: vi.fn() },
    $executeRawUnsafe: vi.fn(),
    $queryRawUnsafe: vi.fn(),
  };
  const eventEmitter = { emit: vi.fn() };
  const service = new SalesService(
    prisma as never,
    {} as never,
    eventEmitter as never,
  );
  return { service, prisma, eventEmitter };
}

describe('SalesService', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('resuelve por FEFO una existencia con lote aunque el frontend no envíe loteId', async () => {
    const { service, prisma } = createSubject();
    prisma.almacen.findFirst.mockResolvedValue({
      id: 'warehouse-1',
      sucursal_id: 'branch-1',
      tipo: almacen_tipo.PRINCIPAL,
      sucursal: { id: 'branch-1' },
    });
    prisma.stock_almacen.findMany.mockResolvedValue([
      {
        lote_id: 'lot-later',
        cantidad_actual: 50,
        cantidad_reservada: 0,
        producto_lote: {
          estado: producto_lote_estado.DISPONIBLE,
          fecha_vencimiento: new Date('2027-06-30T00:00:00.000Z'),
        },
      },
      {
        lote_id: 'lot-fefo',
        cantidad_actual: 50,
        cantidad_reservada: 0,
        producto_lote: {
          estado: producto_lote_estado.POR_VENCER,
          fecha_vencimiento: new Date('2026-12-31T00:00:00.000Z'),
        },
      },
    ]);
    prisma.$executeRawUnsafe.mockResolvedValue(1);
    prisma.$queryRawUnsafe.mockResolvedValue([{ venta_id: 'sale-1' }]);
    prisma.venta.findUniqueOrThrow.mockResolvedValue({
      id: 'sale-1',
      movimiento_id: 'movement-1',
      total: 4,
    });

    await service.createSale(
      {
        negocioId: 'business-1',
        usuarioId: 'user-1',
        rol: { id: 'role-1', nombre: 'PROPIETARIO', nivelJerarquia: 100 },
        permisos: [],
        config: null,
      },
      {
        almacenDespachoId: 'warehouse-1',
        autoCorrelativo: true,
        detalles: [{ productoId: 'product-1', cantidad: 1, precioUnitario: 4 }],
        pagos: [{ metodoPagoId: 'cash-1', monto: 4 }],
      },
    );

    expect(prisma.stock_almacen.findMany).toHaveBeenCalledWith(
      expect.objectContaining({
        where: expect.objectContaining({
          almacen_id: 'warehouse-1',
          producto_id: 'product-1',
        }),
      }),
    );

    const procedureArguments = prisma.$executeRawUnsafe.mock.calls[0];
    const detailsSentToProcedure = JSON.parse(procedureArguments[9] as string);
    expect(detailsSentToProcedure).toEqual([
      expect.objectContaining({
        productoId: 'product-1',
        loteId: 'lot-fefo',
        cantidad: 1,
      }),
    ]);
  });

  it('rechaza una venta cuya cantidad supera el stock disponible', async () => {
    const { service, prisma } = createSubject();
    prisma.almacen.findFirst.mockResolvedValue({
      id: 'warehouse-1',
      sucursal_id: 'branch-1',
      tipo: almacen_tipo.PRINCIPAL,
      sucursal: { id: 'branch-1' },
    });
    prisma.stock_almacen.findMany.mockResolvedValue([
      {
        lote_id: 'lot-1',
        cantidad_actual: 50,
        cantidad_reservada: 0,
        producto: { sku: 'PRD-0001', nombre: 'Papa' },
        producto_lote: {
          estado: producto_lote_estado.DISPONIBLE,
          fecha_vencimiento: new Date('2027-06-30T00:00:00.000Z'),
        },
      },
    ]);

    await expect(
      service.createSale(
        {
          negocioId: 'business-1',
          usuarioId: 'user-1',
          rol: { id: 'role-1', nombre: 'PROPIETARIO', nivelJerarquia: 100 },
          permisos: [],
          config: null,
        },
        {
          almacenDespachoId: 'warehouse-1',
          autoCorrelativo: true,
          detalles: [
            { productoId: 'product-1', cantidad: 7500, precioUnitario: 4 },
          ],
          pagos: [{ metodoPagoId: 'cash-1', monto: 30000 }],
        },
      ),
    ).rejects.toThrow(
      'Stock insuficiente para "PRD-0001 - Papa" en el almacén seleccionado. Disponible: 50; solicitado: 7500.',
    );

    expect(prisma.$executeRawUnsafe).not.toHaveBeenCalled();
  });
});
