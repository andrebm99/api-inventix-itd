import {
  BadRequestException,
  Injectable,
  NotFoundException,
} from '@nestjs/common';
import { EventEmitter2 } from '@nestjs/event-emitter';
import {
  almacen_tipo,
  movimiento_tipo,
  producto_lote_estado,
  venta_estado,
} from '@prisma/client';
import { PrismaService } from '../../core/database/prisma.service.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import { InventoryService } from '../inventory/inventory.service.js';
import type { AnularVentaDto, CreateVentaDto } from './dto/sales.dto.js';

@Injectable()
export class SalesService {
  constructor(
    private readonly prisma: PrismaService,
    private readonly inventoryService: InventoryService,
    private readonly eventEmitter: EventEmitter2,
  ) {}

  async listPaymentMethods() {
    return this.prisma.metodo_pago.findMany({
      where: { activo: true },
      orderBy: { nombre: 'asc' },
    });
  }

  async getCajaTurno(
    negocioId: string,
    filters?: {
      sucursalId?: string;
      almacenId?: string;
      usuarioId?: string;
      metodoPagoId?: string;
      estado?: string;
      fechaDesde?: string;
      fechaHasta?: string;
      limite?: number;
      offset?: number;
    },
  ) {
    // 1. Ejecutar SP de Métricas Contables de Caja
    const rawMetricas: any[] = await this.prisma.$queryRawUnsafe(
      `CALL sp_metricas_caja_ventas(?, ?, ?, ?, ?, ?, ?)`,
      negocioId,
      filters?.sucursalId || null,
      filters?.almacenId || null,
      filters?.usuarioId || null,
      filters?.metodoPagoId || null,
      filters?.fechaDesde ? new Date(filters.fechaDesde) : null,
      filters?.fechaHasta ? new Date(filters.fechaHasta) : null,
    );

    const mRow = rawMetricas?.[0] || {};
    const metricas = {
      totalVentasEmitidas: Number(mRow.f0 ?? mRow.total_ventas_emitidas ?? 0),
      subtotalNeto: Number(mRow.f1 ?? mRow.subtotal_neto ?? 0),
      impuestoTotal: Number(mRow.f2 ?? mRow.impuesto_total ?? 0),
      montoTotalFacturado: Number(mRow.f3 ?? mRow.monto_total_facturado ?? 0),
      montoEfectivo: Number(mRow.f4 ?? mRow.monto_efectivo_caja ?? 0),
      montoTarjetas: Number(mRow.f5 ?? mRow.monto_tarjetas_pos ?? 0),
      montoBilleteras: Number(mRow.f6 ?? mRow.monto_billeteras_digitales ?? 0),
      montoTotalDigital: Number(mRow.f7 ?? mRow.monto_total_digital ?? 0),
      totalVentasAnuladas: Number(mRow.f8 ?? mRow.total_ventas_anuladas ?? 0),
      montoTotalAnulado: Number(mRow.f9 ?? mRow.monto_total_anulado ?? 0),
      periodoDesde: mRow.f10 ?? mRow.periodo_desde,
      periodoHasta: mRow.f11 ?? mRow.periodo_hasta,
    };

    // 2. Ejecutar SP de Listado Filtrado de Ventas para Grilla
    const rawVentas: any[] = await this.prisma.$queryRawUnsafe(
      `CALL sp_listar_ventas_pos(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      negocioId,
      filters?.sucursalId || null,
      filters?.almacenId || null,
      filters?.usuarioId || null,
      filters?.metodoPagoId || null,
      filters?.estado || null,
      filters?.fechaDesde ? new Date(filters.fechaDesde) : null,
      filters?.fechaHasta ? new Date(filters.fechaHasta) : null,
      filters?.limite || 100,
      filters?.offset || 0,
    );

    const ventas = (rawVentas || []).map((row: any) => ({
      filaNro: Number(row.f0 ?? row.fila_nro ?? 1),
      id: row.f1 ?? row.id,
      numeroComprobante: row.f2 ?? row.numero_comprobante,
      fecha: row.f3 ?? row.fecha_venta,
      estado: row.f4 ?? row.estado,
      subtotal: Number(row.f5 ?? row.subtotal ?? 0),
      descuentoGlobal: Number(row.f6 ?? row.descuento_global ?? 0),
      impuesto: Number(row.f7 ?? row.impuesto ?? 0),
      total: Number(row.f8 ?? row.total ?? 0),
      sucursalId: row.f9 ?? row.sucursal_id,
      sucursalNombre: row.f10 ?? row.sucursal_nombre,
      almacenId: row.f11 ?? row.almacen_despacho_id,
      almacenNombre: row.f12 ?? row.almacen_nombre,
      usuarioId: row.f13 ?? row.usuario_id,
      usuarioNombre: row.f14 ?? row.usuario_nombre,
      usuarioCorreo: row.f15 ?? row.usuario_correo,
      movimientoId: row.f16 ?? row.movimiento_id,
      totalUnidades: Number(row.f17 ?? row.total_unidades ?? 0),
      metodosPagoResumen: row.f18 ?? row.metodos_pago_resumen ?? '',
    }));

    const totalRegistros = rawVentas?.[0]
      ? Number(rawVentas[0].f19 ?? rawVentas[0].total_registros ?? 0)
      : 0;
    const limiteEfectivo = filters?.limite
      ? Math.min(Math.max(filters.limite, 1), 500)
      : 100;
    const offsetEfectivo = Math.max(filters?.offset || 0, 0);
    const totalPaginas =
      totalRegistros > 0 ? Math.ceil(totalRegistros / limiteEfectivo) : 0;
    const paginaActual = Math.floor(offsetEfectivo / limiteEfectivo) + 1;

    return {
      metricas,
      ventas,
      paginacion: {
        totalRegistros,
        limite: limiteEfectivo,
        offset: offsetEfectivo,
        totalPaginas,
        paginaActual,
        tieneMas: offsetEfectivo + ventas.length < totalRegistros,
      },
    };
  }

  async listSales(
    negocioId: string,
    filters?: { sucursalId?: string; estado?: venta_estado },
  ) {
    return this.prisma.venta.findMany({
      where: {
        negocio_id: negocioId,
        ...(filters?.sucursalId ? { sucursal_id: filters.sucursalId } : {}),
        ...(filters?.estado ? { estado: filters.estado } : {}),
      },
      include: {
        sucursal: { select: { id: true, nombre: true } },
        almacen: { select: { id: true, nombre: true, tipo: true } },
        usuario: { select: { id: true, nombre: true, correo: true } },
        movimiento: {
          select: {
            id: true,
            tipo: true,
            estado: true,
            motivo: true,
            fecha_aplicacion: true,
            other_movimiento: {
              select: {
                id: true,
                motivo: true,
                fecha_aplicacion: true,
                usuario: { select: { id: true, nombre: true, correo: true } },
              },
            },
          },
        },
        detalle_venta: {
          include: {
            producto: { select: { id: true, nombre: true, sku: true } },
          },
        },
        pago_venta: {
          include: { metodo_pago: { select: { id: true, nombre: true } } },
        },
      },
      orderBy: { fecha_venta: 'desc' },
    });
  }

  async getSale(negocioId: string, id: string) {
    const venta = await this.prisma.venta.findFirst({
      where: { id, negocio_id: negocioId },
      include: {
        sucursal: { select: { id: true, nombre: true } },
        almacen: { select: { id: true, nombre: true, tipo: true } },
        usuario: { select: { id: true, nombre: true, correo: true } },
        movimiento: {
          select: {
            id: true,
            tipo: true,
            estado: true,
            motivo: true,
            fecha_aplicacion: true,
            other_movimiento: {
              select: {
                id: true,
                motivo: true,
                fecha_aplicacion: true,
                usuario: { select: { id: true, nombre: true, correo: true } },
              },
            },
          },
        },
        detalle_venta: {
          include: {
            producto: { select: { id: true, nombre: true, sku: true } },
            producto_lote: { select: { id: true, codigo_lote: true } },
          },
        },
        pago_venta: {
          include: { metodo_pago: { select: { id: true, nombre: true } } },
        },
      },
    });

    if (!venta) {
      throw new NotFoundException('Venta no encontrada');
    }

    return venta;
  }

  private extractErrorMessage(err: any, fallback: string): string {
    const raw = err?.message || '';
    const match =
      raw.match(/Message:\s*`([^`]+)`/) ||
      raw.match(/MESSAGE_TEXT\s*=\s*'([^']+)'/) ||
      raw.match(/ERROR \d+ \(45000\):\s*([^\r\n]+)/);
    return match && match[1] ? match[1].trim() : fallback;
  }

  /**
   * Resuelve el lote real desde el stock del almacén antes de invocar los
   * procedimientos de venta. Esto también cubre productos antiguos que tienen
   * existencias por lote aunque su bandera `maneja_lotes` esté desactivada.
   */
  private async resolveSaleDetails(dto: CreateVentaDto) {
    const saleableLotStates = new Set<producto_lote_estado>([
      producto_lote_estado.DISPONIBLE,
      producto_lote_estado.POR_VENCER,
    ]);

    const requestedByProduct = dto.detalles.reduce((totals, detail) => {
      totals.set(
        detail.productoId,
        (totals.get(detail.productoId) ?? 0) + detail.cantidad,
      );
      return totals;
    }, new Map<string, number>());

    const stocksByProduct = new Map<string, any[]>();

    await Promise.all(
      [...requestedByProduct.entries()].map(
        async ([productoId, requestedQuantity]) => {
          const stocks = await this.prisma.stock_almacen.findMany({
            where: {
              almacen_id: dto.almacenDespachoId,
              producto_id: productoId,
              cantidad_actual: { gt: 0 },
            },
            include: {
              producto: { select: { nombre: true, sku: true } },
              producto_lote: {
                select: { estado: true, fecha_vencimiento: true },
              },
            },
          });

          const saleableStocks = stocks.filter(
            (stock) =>
              !stock.producto_lote ||
              (stock.producto_lote.estado !== null &&
                saleableLotStates.has(stock.producto_lote.estado)),
          );
          const availableQuantity = saleableStocks.reduce(
            (total, stock) =>
              total +
              Math.max(0, stock.cantidad_actual - stock.cantidad_reservada),
            0,
          );

          if (requestedQuantity > availableQuantity) {
            const product = saleableStocks[0]?.producto ?? stocks[0]?.producto;
            const label = product
              ? `${product.sku} - ${product.nombre}`
              : productoId;
            throw new BadRequestException(
              `Stock insuficiente para "${label}" en el almacén seleccionado. Disponible: ${availableQuantity}; solicitado: ${requestedQuantity}.`,
            );
          }

          stocksByProduct.set(productoId, saleableStocks);
        },
      ),
    );

    return dto.detalles.map((detail) => {
      const stocks = stocksByProduct.get(detail.productoId) ?? [];

      const selectedStock = stocks
        .filter(
          (stock) =>
            (!detail.loteId || stock.lote_id === detail.loteId) &&
            stock.cantidad_actual - stock.cantidad_reservada >=
              detail.cantidad &&
            (!stock.producto_lote ||
              (stock.producto_lote.estado !== null &&
                saleableLotStates.has(stock.producto_lote.estado))),
        )
        .sort((left, right) => {
          // FEFO: primero los registros con lote y luego el vencimiento más próximo.
          if (left.lote_id && !right.lote_id) return -1;
          if (!left.lote_id && right.lote_id) return 1;

          const leftExpiry =
            left.producto_lote?.fecha_vencimiento.getTime() ??
            Number.MAX_SAFE_INTEGER;
          const rightExpiry =
            right.producto_lote?.fecha_vencimiento.getTime() ??
            Number.MAX_SAFE_INTEGER;
          return leftExpiry - rightExpiry;
        })[0];

      if (!selectedStock) {
        const product = stocks[0]?.producto;
        const label = product
          ? `${product.sku} - ${product.nombre}`
          : detail.productoId;
        throw new BadRequestException(
          `No existe una existencia disponible con ${detail.cantidad} unidades para "${label}"${
            detail.loteId ? ' en el lote seleccionado' : ''
          }.`,
        );
      }

      selectedStock.cantidad_actual -= detail.cantidad;

      return {
        ...detail,
        loteId: selectedStock.lote_id ?? undefined,
      };
    });
  }

  async createSale(tenant: TenantContext, dto: CreateVentaDto) {
    const almacen = await this.prisma.almacen.findFirst({
      where: {
        id: dto.almacenDespachoId,
        deleted_at: null,
        sucursal: { negocio_id: tenant.negocioId, deleted_at: null },
      },
      include: { sucursal: true },
    });

    if (!almacen) {
      throw new NotFoundException(
        'Almacén de despacho no encontrado en este negocio',
      );
    }

    if (almacen.tipo === almacen_tipo.MERMAS_CUARENTENA) {
      throw new BadRequestException(
        'No se pueden emitir ventas desde un almacén tipificado como MERMAS_CUARENTENA',
      );
    }

    const resolvedDetails = await this.resolveSaleDetails(dto);
    const detallesJson = JSON.stringify(
      resolvedDetails.map((d) => ({
        productoId: d.productoId,
        loteId: d.loteId ?? null,
        cantidad: d.cantidad,
        precioUnitario: d.precioUnitario ?? null,
        descuento: d.descuento ?? 0,
      })),
    );

    const pagosJson = JSON.stringify(
      dto.pagos.map((p) => ({
        metodoPagoId: p.metodoPagoId,
        monto: p.monto,
        referencia: p.referencia?.trim() ?? null,
      })),
    );

    try {
      await this.prisma.$executeRawUnsafe(
        `CALL sp_registrar_venta_pos(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, @p_venta_id, @p_num_comp, @p_mov_id, @p_total)`,
        tenant.negocioId,
        almacen.sucursal_id,
        dto.almacenDespachoId,
        tenant.usuarioId,
        dto.tipoComprobante || 'BOLETA',
        dto.autoCorrelativo ? null : dto.numeroComprobante?.trim() || null,
        dto.descuentoGlobal ?? 0,
        dto.tasaImpuesto ?? 0,
        detallesJson,
        pagosJson,
      );
    } catch (err: any) {
      throw new BadRequestException(
        this.extractErrorMessage(
          err,
          'Error al registrar la venta en el punto de venta',
        ),
      );
    }

    const outResult = await this.prisma.$queryRawUnsafe<
      Array<{ venta_id: string }>
    >('SELECT @p_venta_id AS venta_id;');
    const ventaId = outResult[0]?.venta_id;

    if (!ventaId) {
      throw new BadRequestException(
        'No se pudo obtener el identificador de la venta procesada',
      );
    }

    const created = await this.prisma.venta.findUniqueOrThrow({
      where: { id: ventaId },
      include: {
        detalle_venta: {
          include: {
            producto: { select: { id: true, nombre: true, sku: true } },
            producto_lote: { select: { id: true, codigo_lote: true } },
          },
        },
        pago_venta: {
          include: { metodo_pago: { select: { id: true, nombre: true } } },
        },
        movimiento: {
          select: { id: true, tipo: true, estado: true },
        },
      },
    });

    this.eventEmitter.emit('sales.sale.created', {
      negocioId: tenant.negocioId,
      ventaId: created.id,
      movimientoId: created.movimiento_id,
      total: Number(created.total),
    });

    return created;
  }

  async cancelSale(tenant: TenantContext, id: string, dto?: AnularVentaDto) {
    const motivo = dto?.motivo?.trim() || '';

    try {
      await this.prisma.$executeRawUnsafe(
        `CALL sp_anular_venta(?, ?, ?, ?, @p_mov_reverso_id)`,
        id,
        tenant.negocioId,
        tenant.usuarioId,
        motivo,
      );
    } catch (err: any) {
      throw new BadRequestException(
        this.extractErrorMessage(
          err,
          'Error al anular el comprobante de venta',
        ),
      );
    }

    const outResult = await this.prisma.$queryRawUnsafe<
      Array<{ mov_reverso_id: string | null }>
    >('SELECT @p_mov_reverso_id AS mov_reverso_id;');
    const movReversoId = outResult[0]?.mov_reverso_id;

    const ventaAnulada = await this.prisma.venta.findUniqueOrThrow({
      where: { id },
      include: {
        detalle_venta: {
          include: {
            producto: { select: { id: true, nombre: true, sku: true } },
            producto_lote: { select: { id: true, codigo_lote: true } },
          },
        },
        pago_venta: {
          include: { metodo_pago: { select: { id: true, nombre: true } } },
        },
        movimiento: {
          select: { id: true, tipo: true, estado: true },
        },
      },
    });

    const movimientoReversion = movReversoId
      ? await this.prisma.movimiento.findUnique({
          where: { id: movReversoId },
          include: { detalle_movimiento: true },
        })
      : null;

    this.eventEmitter.emit('sales.sale.cancelled', {
      negocioId: tenant.negocioId,
      ventaId: id,
    });

    return { venta: ventaAnulada, movimientoReversion };
  }
}
