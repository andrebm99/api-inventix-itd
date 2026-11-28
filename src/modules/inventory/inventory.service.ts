import {
  BadRequestException,
  ForbiddenException,
  Injectable,
  NotFoundException,
} from '@nestjs/common';
import { EventEmitter2 } from '@nestjs/event-emitter';
import {
  almacen_tipo,
  movimiento_estado,
  movimiento_tipo,
  Prisma,
  producto_lote_estado,
} from '@prisma/client';
import { PrismaService } from '../../core/database/prisma.service.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import type {
  AnularMovimientoDto,
  CreateMovimientoDto,
  ListMovimientosQueryDto,
  UpdateMovimientoDto,
} from './dto/inventory.dto.js';

export interface MovementLineInput {
  productoId: string;
  loteId?: string | null;
  numeroLote?: string;
  codigoLote?: string;
  fechaVencimiento?: string;
  fechaFabricacion?: string;
  cantidad: number;
  costoUnitario?: number;
  descuentoUnitario?: number;
}

@Injectable()
export class InventoryService {
  constructor(
    private readonly prisma: PrismaService,
    private readonly eventEmitter: EventEmitter2,
  ) {}

  // ==================== STOCK EN TIEMPO REAL ====================

  async listStock(
    negocioId: string,
    filters?: {
      almacenId?: string;
      sucursalId?: string;
      productoId?: string;
      soloConStock?: boolean;
    },
  ) {
    const rows = await this.prisma.stock_almacen.findMany({
      where: {
        almacen: {
          deleted_at: null,
          sucursal: {
            negocio_id: negocioId,
            deleted_at: null,
            ...(filters?.sucursalId ? { id: filters.sucursalId } : {}),
          },
          ...(filters?.almacenId ? { id: filters.almacenId } : {}),
        },
        producto: {
          negocio_id: negocioId,
          deleted_at: null,
          ...(filters?.productoId ? { id: filters.productoId } : {}),
        },
        ...(filters?.soloConStock ? { cantidad_actual: { gt: 0 } } : {}),
      },
      include: {
        almacen: {
          select: {
            id: true,
            nombre: true,
            tipo: true,
            sucursal: { select: { id: true, nombre: true } },
          },
        },
        producto: {
          select: {
            id: true,
            nombre: true,
            sku: true,
            codigo_barras: true,
            costo_promedio: true,
            precio_venta_base: true,
          },
        },
        producto_lote: {
          select: {
            id: true,
            codigo_lote: true,
            fecha_vencimiento: true,
            estado: true,
          },
        },
      },
      orderBy: [{ updated_at: 'desc' }],
    });

    return rows.map((row) => ({
      ...row,
      cantidad_disponible: row.cantidad_actual - row.cantidad_reservada,
    }));
  }

  async findStockByCode(negocioId: string, codigoExistencia: string) {
    const stock = await this.prisma.stock_almacen.findFirst({
      where: {
        codigo_existencia: codigoExistencia.trim(),
        almacen: {
          deleted_at: null,
          sucursal: { negocio_id: negocioId, deleted_at: null },
        },
      },
      include: {
        almacen: {
          select: {
            id: true,
            nombre: true,
            tipo: true,
            sucursal: { select: { id: true, nombre: true } },
          },
        },
        producto: {
          select: {
            id: true,
            nombre: true,
            sku: true,
            codigo_barras: true,
            costo_promedio: true,
            precio_venta_base: true,
          },
        },
        producto_lote: true,
      },
    });

    if (!stock) {
      throw new NotFoundException(`No se encontró existencia con código ${codigoExistencia}`);
    }

    return {
      ...stock,
      cantidad_disponible: stock.cantidad_actual - stock.cantidad_reservada,
    };
  }

  // ==================== KÁRDEX Y MOVIMIENTOS ====================

  async listMovements(
    negocioId: string,
    filters?: ListMovimientosQueryDto,
  ) {
    const page = Math.max(1, Number(filters?.page || 1));
    const limit = Math.min(500, Math.max(1, Number(filters?.limit || 10)));
    const offset = (page - 1) * limit;

    const fechaDesde = filters?.fechaDesde ? new Date(filters.fechaDesde) : null;
    const fechaHasta = filters?.fechaHasta ? new Date(filters.fechaHasta) : null;

    const rows: any[] = await this.prisma.$queryRawUnsafe(
      `CALL sp_listar_movimientos(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);`,
      negocioId,
      filters?.sucursalId || null,
      filters?.almacenId || null,
      filters?.tipo || null,
      filters?.estado || null,
      filters?.productoId || null,
      filters?.proveedorId || null,
      fechaDesde,
      fechaHasta,
      filters?.search?.trim() || null,
      filters?.ordenarPor || 'FECHA_DESC',
      limit,
      offset,
    );

    const totalRegistros = rows.length > 0 ? Number(rows[0].f28 ?? rows[0].total_registros ?? 0) : 0;
    const totalPaginas = Math.ceil(totalRegistros / limit) || 1;

    const data = rows.map((r) => {
      const rawJson = r.f27 ?? r.detalles_json;
      let rawDetalles: any[] = [];
      if (typeof rawJson === 'string') {
        try {
          rawDetalles = JSON.parse(rawJson);
        } catch {
          rawDetalles = [];
        }
      } else if (Array.isArray(rawJson)) {
        rawDetalles = rawJson;
      }

      const detalles = rawDetalles.map((d: any) => ({
        id: d.detalle_id,
        productoId: d.producto_id,
        cantidad: Number(d.cantidad || 0),
        costoUnitario: Number(d.costo_unitario || 0),
        descuentoUnitario: Number(d.descuento_unitario || 0),
        producto: {
          id: d.producto_id,
          sku: d.sku,
          nombre: d.producto_nombre,
        },
        producto_lote: d.lote_id
          ? {
              id: d.lote_id,
              codigo_lote: d.codigo_lote,
              fecha_vencimiento: d.fecha_vencimiento,
            }
          : null,
        lote: d.lote_id
          ? {
              id: d.lote_id,
              codigoLote: d.codigo_lote,
              fechaVencimiento: d.fecha_vencimiento,
            }
          : null,
      }));

      const id = r.f1 ?? r.id;
      const negocioId = r.f2 ?? r.negocio_id;
      const sucursalId = r.f3 ?? r.sucursal_id;
      const sucursalNombre = r.f4 ?? r.sucursal_nombre;
      const almacenOrigenId = r.f5 ?? r.almacen_origen_id;
      const almacenOrigenNombre = r.f6 ?? r.almacen_origen_nombre;
      const almacenOrigenTipo = r.f7 ?? r.almacen_origen_tipo;
      const almacenDestinoId = r.f8 ?? r.almacen_destino_id;
      const almacenDestinoNombre = r.f9 ?? r.almacen_destino_nombre;
      const almacenDestinoTipo = r.f10 ?? r.almacen_destino_tipo;
      const proveedorId = r.f11 ?? r.proveedor_id;
      const proveedorNombre = r.f12 ?? r.proveedor_nombre;
      const proveedorRuc = r.f13 ?? r.proveedor_ruc;
      const usuarioId = r.f14 ?? r.usuario_id;
      const usuarioNombre = r.f15 ?? r.usuario_nombre;
      const usuarioCorreo = r.f16 ?? r.usuario_correo;
      const tipo = r.f17 ?? r.tipo;
      const estado = r.f18 ?? r.estado;
      const motivo = r.f19 ?? r.motivo;
      const codigoTransferencia = r.f20 ?? r.codigo_transferencia;
      const movimientoReversoId = r.f21 ?? r.movimiento_reverso_id;
      const fechaRegistro = r.f22 ?? r.fecha_registro;
      const fechaAplicacion = r.f23 ?? r.fecha_aplicacion;
      const totalItems = Number(r.f24 ?? r.total_items ?? 0);
      const totalUnidades = Number(r.f25 ?? r.total_unidades ?? 0);
      const costoTotalMovimiento = Number(r.f26 ?? r.costo_total_movimiento ?? 0);

      return {
        filaNro: Number(r.f0 ?? r.fila_nro ?? 1),
        id,
        negocioId,
        sucursalId,
        sucursal: sucursalId ? { id: sucursalId, nombre: sucursalNombre } : null,
        almacenOrigenId,
        almacenOrigen: almacenOrigenId
          ? { id: almacenOrigenId, nombre: almacenOrigenNombre, tipo: almacenOrigenTipo }
          : null,
        almacenDestinoId,
        almacenDestino: almacenDestinoId
          ? { id: almacenDestinoId, nombre: almacenDestinoNombre, tipo: almacenDestinoTipo }
          : null,
        proveedorId,
        proveedor: proveedorId
          ? {
              id: proveedorId,
              razonSocial: proveedorNombre,
              razon_social: proveedorNombre,
              ruc: proveedorRuc,
              nombre: proveedorNombre,
            }
          : null,
        usuarioId,
        usuario: usuarioId
          ? { id: usuarioId, nombre: usuarioNombre, correo: usuarioCorreo }
          : null,
        tipo,
        estado,
        motivo,
        codigoTransferencia,
        movimientoReversoId,
        fecha: fechaRegistro,
        fechaRegistro,
        fechaAplicacion,
        totalItems,
        totalUnidades,
        costoTotalMovimiento,
        detalles,
        detalle_movimiento: detalles,
      };
    });

    if (filters?.paginate === false) {
      return data;
    }

    return {
      data,
      paginacion: {
        totalRegistros,
        totalPaginas,
        paginaActual: page,
        limite: limit,
        tieneMas: page < totalPaginas,
      },
    };
  }

  async getMovement(negocioId: string, id: string) {
    const mov = await this.prisma.movimiento.findFirst({
      where: { id, negocio_id: negocioId },
      include: {
        sucursal: { select: { id: true, nombre: true } },
        almacen_movimiento_almacen_origen_idToalmacen: {
          select: { id: true, nombre: true, tipo: true },
        },
        almacen_movimiento_almacen_destino_idToalmacen: {
          select: { id: true, nombre: true, tipo: true },
        },
        proveedor: { select: { id: true, razon_social: true, ruc: true } },
        usuario: { select: { id: true, nombre: true, correo: true } },
        movimiento: { select: { id: true, tipo: true, estado: true, motivo: true } },
        other_movimiento: { select: { id: true, tipo: true, estado: true, motivo: true } },
        detalle_movimiento: {
          include: {
            producto: { select: { id: true, nombre: true, sku: true } },
            producto_lote: { select: { id: true, codigo_lote: true, fecha_vencimiento: true } },
          },
        },
      },
    });

    if (!mov) {
      throw new NotFoundException('Movimiento no encontrado');
    }

    return mov;
  }

  private extractErrorMessage(err: any, fallback: string): string {
    const raw = err?.message || '';
    const match =
      raw.match(/Message:\s*`([^`]+)`/) ||
      raw.match(/MESSAGE_TEXT\s*=\s*'([^']+)'/) ||
      raw.match(/ERROR \d+ \(45000\):\s*([^\r\n]+)/);
    return match && match[1] ? match[1].trim() : fallback;
  }

  async createMovement(tenant: TenantContext, dto: CreateMovimientoDto) {
    if (dto.completarInmediato) {
      const canApprove =
        tenant.rol.nivelJerarquia >= 100 || tenant.permisos.includes('inventario:approve');
      if (!canApprove) {
        throw new ForbiddenException(
          'No tienes permiso inventario:approve para completar movimientos inmediatamente',
        );
      }
    }

    let sucursalId = dto.sucursalId;
    if (!sucursalId) {
      const whId = dto.almacenDestinoId || dto.almacenOrigenId;
      if (whId) {
        const wh = await this.prisma.almacen.findFirst({
          where: { id: whId },
          select: { sucursal_id: true },
        });
        sucursalId = wh?.sucursal_id;
      }
      if (!sucursalId) {
        const suc = await this.prisma.sucursal.findFirst({
          where: { negocio_id: tenant.negocioId, deleted_at: null },
          select: { id: true },
        });
        sucursalId = suc?.id;
      }
      if (!sucursalId) {
        throw new BadRequestException('No se encontró sucursal activa para este movimiento');
      }
    }

    if (
      dto.tipo === movimiento_tipo.ENTRADA_COMPRA &&
      dto.completarInmediato &&
      dto.proveedorId &&
      dto.almacenDestinoId
    ) {
      return this.registrarCompraSp(tenant, dto, sucursalId);
    }

    if (
      dto.tipo === movimiento_tipo.TRASLADO_INTERNO &&
      dto.completarInmediato &&
      dto.almacenOrigenId &&
      dto.almacenDestinoId
    ) {
      return this.transferirAlmacenSp(tenant, dto);
    }

    if (
      dto.tipo === movimiento_tipo.SALIDA_MERMA &&
      dto.completarInmediato &&
      dto.almacenOrigenId
    ) {
      return this.salidaMermaSp(tenant, dto);
    }

    const created = await this.prisma.$transaction(async (tx) => {
      const mov = await this.createDraftMovementInTx(tx, {
        negocioId: tenant.negocioId,
        sucursalId,
        usuarioId: tenant.usuarioId,
        tipo: dto.tipo,
        almacenOrigenId: dto.almacenOrigenId ?? null,
        almacenDestinoId: dto.almacenDestinoId ?? null,
        proveedorId: dto.proveedorId ?? null,
        motivo: dto.motivo?.trim() || `Movimiento de ${dto.tipo}`,
        codigoTransferencia: dto.codigoTransferencia?.trim() ?? null,
        detalles: dto.detalles,
      });

      if (dto.completarInmediato) {
        return this.completeMovementInTx(tx, tenant, mov.id);
      }

      return mov;
    });

    if (created.estado === movimiento_estado.COMPLETADO) {
      this.eventEmitter.emit('inventory.movement.completed', {
        negocioId: tenant.negocioId,
        movimientoId: created.id,
        tipo: created.tipo,
      });
    }

    return created;
  }

  async registrarCompraSp(tenant: TenantContext, dto: CreateMovimientoDto, sucursalId: string) {
    const payloadJson = JSON.stringify(
      dto.detalles.map((d) => ({
        producto_id: d.productoId,
        cantidad: d.cantidad,
        costo_unitario: d.costoUnitario ?? 0,
        descuento_unitario: d.descuentoUnitario ?? 0,
        codigo_lote: d.codigoLote || d.numeroLote || null,
        fecha_fabricacion: d.fechaFabricacion || null,
        fecha_vencimiento: d.fechaVencimiento || null,
      })),
    );

    try {
      await this.prisma.$queryRawUnsafe(
        `CALL sp_registrar_compra(?, ?, ?, ?, ?, ?, ?, ?, @p_mov_id, @p_total, @p_items);`,
        tenant.negocioId,
        sucursalId,
        dto.almacenDestinoId,
        dto.proveedorId,
        tenant.usuarioId,
        'FACTURA',
        dto.codigoTransferencia || dto.motivo || `COMPRA-${Date.now()}`,
        payloadJson,
      );

      const outResult: any[] = await this.prisma.$queryRawUnsafe(
        `SELECT @p_mov_id AS movimientoId, @p_total AS totalCompra, @p_items AS itemsProcesados;`,
      );
      const out = outResult?.[0] || {};
      const movimientoId = out.movimientoId || out.f0;

      const fullMov = await this.getMovement(tenant.negocioId, movimientoId);

      this.eventEmitter.emit('inventory.movement.completed', {
        negocioId: tenant.negocioId,
        movimientoId: fullMov.id,
        tipo: fullMov.tipo,
      });

      return fullMov;
    } catch (err: any) {
      const raw = err?.message || '';
      if (raw.includes('45000') || raw.includes('Code: `1644`')) {
        throw new BadRequestException(
          this.extractErrorMessage(err, 'Error al registrar la compra en inventario'),
        );
      }
      throw err;
    }
  }

  async transferirAlmacenSp(tenant: TenantContext, dto: CreateMovimientoDto) {
    const payloadJson = JSON.stringify(
      dto.detalles.map((d) => ({
        producto_id: d.productoId,
        cantidad: d.cantidad,
        lote_id: d.loteId || null,
      })),
    );

    try {
      await this.prisma.$queryRawUnsafe(
        `CALL sp_transferir_almacen(?, ?, ?, ?, ?, ?, ?, @p_mov_id, @p_codigo_trf, @p_items, @p_total);`,
        tenant.negocioId,
        tenant.usuarioId,
        dto.almacenOrigenId,
        dto.almacenDestinoId,
        dto.motivo?.trim() || null,
        dto.codigoTransferencia?.trim() || null,
        payloadJson,
      );

      const outResult: any[] = await this.prisma.$queryRawUnsafe(
        `SELECT @p_mov_id AS movimientoId, @p_codigo_trf AS codigoTransferencia, @p_items AS itemsProcesados, @p_total AS totalUnidades;`,
      );
      const out = outResult?.[0] || {};
      const movimientoId = out.movimientoId || out.f0;

      const fullMov = await this.getMovement(tenant.negocioId, movimientoId);

      this.eventEmitter.emit('inventory.movement.completed', {
        negocioId: tenant.negocioId,
        movimientoId: fullMov.id,
        tipo: fullMov.tipo,
      });

      return fullMov;
    } catch (err: any) {
      const raw = err?.message || '';
      if (raw.includes('45000') || raw.includes('Code: `1644`')) {
        throw new BadRequestException(
          this.extractErrorMessage(err, 'Error al ejecutar la transferencia de almacén'),
        );
      }
      throw err;
    }
  }

  async salidaMermaSp(tenant: TenantContext, dto: CreateMovimientoDto) {
    const payloadJson = JSON.stringify(
      dto.detalles.map((d) => ({
        producto_id: d.productoId,
        cantidad: d.cantidad,
        lote_id: d.loteId || null,
      })),
    );

    try {
      await this.prisma.$queryRawUnsafe(
        `CALL sp_salida_merma(?, ?, ?, ?, ?, ?, @p_mov_id, @p_items, @p_unidades, @p_perdida);`,
        tenant.negocioId,
        tenant.usuarioId,
        dto.almacenOrigenId,
        dto.almacenDestinoId || null,
        dto.motivo?.trim() || 'Salida por merma y deterioro de mercadería',
        payloadJson,
      );

      const outResult: any[] = await this.prisma.$queryRawUnsafe(
        `SELECT @p_mov_id AS movimientoId, @p_items AS itemsProcesados, @p_unidades AS totalUnidades, @p_perdida AS costoTotalPerdida;`,
      );
      const out = outResult?.[0] || {};
      const movimientoId = out.movimientoId || out.f0;

      const fullMov = await this.getMovement(tenant.negocioId, movimientoId);

      this.eventEmitter.emit('inventory.movement.completed', {
        negocioId: tenant.negocioId,
        movimientoId: fullMov.id,
        tipo: fullMov.tipo,
      });

      return fullMov;
    } catch (err: any) {
      const raw = err?.message || '';
      if (raw.includes('45000') || raw.includes('Code: `1644`')) {
        throw new BadRequestException(
          this.extractErrorMessage(err, 'Error al registrar la salida por merma'),
        );
      }
      throw err;
    }
  }

  async updateMovement(tenant: TenantContext, id: string, dto: UpdateMovimientoDto) {
    const mov = await this.prisma.movimiento.findFirst({
      where: { id, negocio_id: tenant.negocioId },
      include: { detalle_movimiento: true },
    });
    if (!mov) {
      throw new NotFoundException('Movimiento no encontrado');
    }
    if (mov.estado === movimiento_estado.ANULADO) {
      throw new BadRequestException('No se puede editar un movimiento que ya está anulado');
    }

    return this.prisma.$transaction(async (tx) => {
      const wasCompleted = mov.estado === movimiento_estado.COMPLETADO;
      const allowNegative = tenant.config?.permite_stock_negativo ?? false;

      // 1. Si estaba COMPLETADO, revertimos primero el stock previo antes de aplicar los nuevos valores
      if (wasCompleted) {
        for (const line of mov.detalle_movimiento) {
          if (mov.almacen_destino_id) {
            await this.adjustStockInTx(tx, {
              almacenId: mov.almacen_destino_id,
              productoId: line.producto_id,
              loteId: line.lote_id,
              delta: -line.cantidad,
              allowNegative,
            });
          }
          if (mov.almacen_origen_id) {
            await this.adjustStockInTx(tx, {
              almacenId: mov.almacen_origen_id,
              productoId: line.producto_id,
              loteId: line.lote_id,
              delta: line.cantidad,
              allowNegative: true,
            });
          }
        }
      }

      const tipo = dto.tipo ?? mov.tipo;
      const almacenOrigenId = dto.almacenOrigenId !== undefined ? dto.almacenOrigenId : mov.almacen_origen_id;
      const almacenDestinoId = dto.almacenDestinoId !== undefined ? dto.almacenDestinoId : mov.almacen_destino_id;
      this.validateMovementWarehousesShape(tipo, almacenOrigenId, almacenDestinoId);

      let finalDetalles = mov.detalle_movimiento;
      if (dto.detalles && dto.detalles.length > 0) {
        await tx.detalle_movimiento.deleteMany({ where: { movimiento_id: id } });

        const createdLines: any[] = [];
        for (const line of dto.detalles) {
          const producto = await tx.producto.findFirst({
            where: { id: line.productoId, negocio_id: tenant.negocioId, deleted_at: null },
          });
          if (!producto) {
            throw new NotFoundException(`Producto ${line.productoId} no encontrado`);
          }

          let resolvedLoteId: string | null = line.loteId ?? null;
          const lotCode = (line.numeroLote || line.codigoLote)?.trim();

          if (lotCode && line.fechaVencimiento) {
            let existingLot = await tx.producto_lote.findFirst({
              where: { producto_id: producto.id, codigo_lote: lotCode },
            });
            if (!existingLot) {
              const expiration = new Date(
                line.fechaVencimiento.length === 10
                  ? `${line.fechaVencimiento}T12:00:00Z`
                  : line.fechaVencimiento,
              );
              const fab = line.fechaFabricacion
                ? new Date(
                    line.fechaFabricacion.length === 10
                      ? `${line.fechaFabricacion}T12:00:00Z`
                      : line.fechaFabricacion,
                  )
                : null;
              existingLot = await tx.producto_lote.create({
                data: {
                  producto_id: producto.id,
                  codigo_lote: lotCode,
                  fecha_vencimiento: expiration,
                  fecha_fabricacion: fab,
                  estado: producto_lote_estado.DISPONIBLE,
                },
              });
            }
            resolvedLoteId = existingLot.id;
          }

          const createdLine = await tx.detalle_movimiento.create({
            data: {
              movimiento_id: id,
              producto_id: producto.id,
              lote_id: resolvedLoteId,
              cantidad: line.cantidad,
              costo_unitario: line.costoUnitario ?? Number(producto.costo_promedio ?? 0),
              descuento_unitario: line.descuentoUnitario ?? 0,
            },
          });
          createdLines.push(createdLine);
        }
        finalDetalles = createdLines;
      }

      await tx.movimiento.update({
        where: { id },
        data: {
          tipo,
          almacen_origen_id: almacenOrigenId,
          almacen_destino_id: almacenDestinoId,
          proveedor_id: dto.proveedorId !== undefined ? dto.proveedorId : mov.proveedor_id,
          motivo: dto.motivo ? dto.motivo.trim() : mov.motivo,
          codigo_transferencia: dto.codigoTransferencia !== undefined ? dto.codigoTransferencia?.trim() ?? null : mov.codigo_transferencia,
        },
      });

      // 2. Si estaba COMPLETADO, aplicamos el nuevo stock (recalculando el inventario)
      if (wasCompleted) {
        for (const line of finalDetalles) {
          if (almacenDestinoId) {
            await this.adjustStockInTx(tx, {
              almacenId: almacenDestinoId,
              productoId: line.producto_id,
              loteId: line.lote_id,
              delta: line.cantidad,
              allowNegative: true,
            });
          }
          if (almacenOrigenId) {
            await this.adjustStockInTx(tx, {
              almacenId: almacenOrigenId,
              productoId: line.producto_id,
              loteId: line.lote_id,
              delta: -line.cantidad,
              allowNegative,
            });
          }
        }
      }

      return this.getMovement(tenant.negocioId, id);
    });
  }

  async approveMovement(tenant: TenantContext, id: string) {
    const mov = await this.prisma.movimiento.findFirst({
      where: { id, negocio_id: tenant.negocioId },
    });
    if (!mov) {
      throw new NotFoundException('Movimiento no encontrado');
    }
    if (mov.estado !== movimiento_estado.BORRADOR) {
      throw new BadRequestException(
        `Solo se pueden aprobar movimientos en BORRADOR (estado actual: ${mov.estado})`,
      );
    }

    return this.prisma.movimiento.update({
      where: { id },
      data: { estado: movimiento_estado.APROBADO },
    });
  }

  async completeMovement(tenant: TenantContext, id: string) {
    const completed = await this.prisma.$transaction((tx) =>
      this.completeMovementInTx(tx, tenant, id),
    );

    this.eventEmitter.emit('inventory.movement.completed', {
      negocioId: tenant.negocioId,
      movimientoId: completed.id,
      tipo: completed.tipo,
    });

    return completed;
  }

  async cancelMovement(tenant: TenantContext, id: string, dto?: AnularMovimientoDto) {
    const result = await this.prisma.$transaction((tx) =>
      this.cancelMovementInTx(tx, tenant, id, dto?.motivo),
    );

    if (result.reverso) {
      this.eventEmitter.emit('inventory.movement.completed', {
        negocioId: tenant.negocioId,
        movimientoId: result.reverso.id,
        tipo: result.reverso.tipo,
      });
    }

    return result;
  }

  // ==================== MÉTODOS TRANSACCIONALES REUTILIZABLES ====================

  async createDraftMovementInTx(
    tx: Prisma.TransactionClient,
    input: {
      negocioId: string;
      sucursalId: string;
      usuarioId: string;
      tipo: movimiento_tipo;
      almacenOrigenId: string | null;
      almacenDestinoId: string | null;
      proveedorId: string | null;
      motivo: string;
      codigoTransferencia: string | null;
      detalles: MovementLineInput[];
    },
  ) {
    this.validateMovementWarehousesShape(input.tipo, input.almacenOrigenId, input.almacenDestinoId);

    const sucursal = await tx.sucursal.findFirst({
      where: { id: input.sucursalId, negocio_id: input.negocioId, deleted_at: null },
    });
    if (!sucursal) {
      throw new NotFoundException('Sucursal no encontrada en este negocio');
    }

    let origen = null;
    if (input.almacenOrigenId) {
      origen = await tx.almacen.findFirst({
        where: {
          id: input.almacenOrigenId,
          deleted_at: null,
          sucursal: { negocio_id: input.negocioId, deleted_at: null },
        },
      });
      if (!origen) {
        throw new NotFoundException('Almacén de origen no encontrado en este negocio');
      }
    }

    let destino = null;
    if (input.almacenDestinoId) {
      destino = await tx.almacen.findFirst({
        where: {
          id: input.almacenDestinoId,
          deleted_at: null,
          sucursal: { negocio_id: input.negocioId, deleted_at: null },
        },
      });
      if (!destino) {
        throw new NotFoundException('Almacén de destino no encontrado en este negocio');
      }
    }

    if (origen?.tipo === almacen_tipo.MERMAS_CUARENTENA) {
      if (input.tipo === movimiento_tipo.SALIDA_VENTA) {
        throw new BadRequestException(
          'No se pueden despachar ventas desde almacenes de MERMAS_CUARENTENA',
        );
      }
      if (
        input.tipo === movimiento_tipo.TRASLADO_INTERNO &&
        destino?.tipo === almacen_tipo.EXPOSICION
      ) {
        throw new BadRequestException(
          'No se pueden trasladar artículos desde MERMAS_CUARENTENA hacia piso de EXPOSICION',
        );
      }
    }

    if (input.proveedorId) {
      const prov = await tx.proveedor.findFirst({
        where: { id: input.proveedorId, negocio_id: input.negocioId, deleted_at: null },
      });
      if (!prov) {
        throw new NotFoundException('Proveedor no encontrado en este negocio');
      }
    }

    const validatedLines: Array<{
      producto_id: string;
      lote_id: string | null;
      cantidad: number;
      costo_unitario: number;
      descuento_unitario: number;
    }> = [];

    for (const line of input.detalles) {
      const producto = await tx.producto.findFirst({
        where: { id: line.productoId, negocio_id: input.negocioId, deleted_at: null },
      });
      if (!producto) {
        throw new NotFoundException(`Producto ${line.productoId} no encontrado`);
      }

      let resolvedLoteId: string | null = line.loteId ?? null;
      const lotCode = (line.numeroLote || line.codigoLote)?.trim();

      if (lotCode && line.fechaVencimiento) {
        let existingLot = await tx.producto_lote.findFirst({
          where: { producto_id: producto.id, codigo_lote: lotCode },
        });
        if (!existingLot) {
          const expiration = new Date(
            line.fechaVencimiento.length === 10
              ? `${line.fechaVencimiento}T12:00:00Z`
              : line.fechaVencimiento,
          );
          const fab = line.fechaFabricacion
            ? new Date(
                line.fechaFabricacion.length === 10
                  ? `${line.fechaFabricacion}T12:00:00Z`
                  : line.fechaFabricacion,
              )
            : null;
          existingLot = await tx.producto_lote.create({
            data: {
              producto_id: producto.id,
              codigo_lote: lotCode,
              fecha_vencimiento: expiration,
              fecha_fabricacion: fab,
              estado: producto_lote_estado.DISPONIBLE,
            },
          });
        }
        resolvedLoteId = existingLot.id;
      } else if (producto.maneja_lotes) {
        if (!resolvedLoteId) {
          const fefoLote = await tx.stock_almacen.findFirst({
            where: {
              ...(input.almacenOrigenId ? { almacen_id: input.almacenOrigenId } : {}),
              producto_id: producto.id,
              lote_id: { not: null },
              cantidad_actual: { gt: 0 },
              producto_lote: {
                estado: {
                  in: [
                    producto_lote_estado.DISPONIBLE,
                    producto_lote_estado.POR_VENCER,
                  ],
                },
                fecha_vencimiento: { gt: new Date() },
              },
            },
            include: { producto_lote: true },
            orderBy: { producto_lote: { fecha_vencimiento: 'asc' } },
          });
          if (fefoLote?.lote_id) {
            resolvedLoteId = fefoLote.lote_id;
          } else {
            const anyActive = await tx.producto_lote.findFirst({
              where: {
                producto_id: producto.id,
                estado: {
                  in: [
                    producto_lote_estado.DISPONIBLE,
                    producto_lote_estado.POR_VENCER,
                  ],
                },
                fecha_vencimiento: { gt: new Date() },
              },
              orderBy: { fecha_vencimiento: 'asc' },
            });
            if (anyActive) {
              resolvedLoteId = anyActive.id;
            } else {
              throw new BadRequestException(
                `El producto "${producto.nombre}" requiere especificar un loteId o no tiene lotes activos disponibles`,
              );
            }
          }
        }
        if (!resolvedLoteId) {
          throw new BadRequestException(
            `No se pudo determinar un lote válido para "${producto.nombre}"`,
          );
        }
        const lote = await tx.producto_lote.findFirst({
          where: { id: resolvedLoteId, producto_id: producto.id },
        });
        if (!lote) {
          throw new NotFoundException(`Lote ${resolvedLoteId} no pertenece al producto`);
        }
        if (
          (input.tipo === movimiento_tipo.SALIDA_VENTA ||
            input.tipo === movimiento_tipo.TRASLADO_INTERNO) &&
          (lote.estado === producto_lote_estado.VENCIDO ||
            lote.estado === producto_lote_estado.CUARENTENA)
        ) {
          throw new BadRequestException(
            `El lote ${lote.codigo_lote} está en estado ${lote.estado} y no puede despacharse`,
          );
        }
      } else {
        if (!resolvedLoteId && input.almacenOrigenId) {
          const originLot = await tx.stock_almacen.findFirst({
            where: {
              almacen_id: input.almacenOrigenId,
              producto_id: producto.id,
              cantidad_actual: { gt: 0 },
            },
            orderBy: { cantidad_actual: 'desc' },
          });
          if (originLot?.lote_id) {
            resolvedLoteId = originLot.lote_id;
          }
        }
      }

      if (input.almacenOrigenId) {
        const originStockAgg = await tx.stock_almacen.aggregate({
          where: {
            almacen_id: input.almacenOrigenId,
            producto_id: producto.id,
          },
          _sum: { cantidad_actual: true, cantidad_reservada: true },
        });

        const currentAvailable =
          (originStockAgg._sum.cantidad_actual ?? 0) -
          (originStockAgg._sum.cantidad_reservada ?? 0);

        if (currentAvailable < line.cantidad) {
          throw new BadRequestException(
            `Stock insuficiente para "${producto.nombre}" en el almacén de origen (disponible: ${Math.max(0, currentAvailable)}, solicitado: ${line.cantidad})`,
          );
        }
      }

      validatedLines.push({
        producto_id: producto.id,
        lote_id: resolvedLoteId,
        cantidad: line.cantidad,
        costo_unitario: line.costoUnitario ?? Number(producto.costo_promedio ?? 0),
        descuento_unitario: line.descuentoUnitario ?? 0,
      });
    }

    return tx.movimiento.create({
      data: {
        negocio_id: input.negocioId,
        sucursal_id: input.sucursalId,
        almacen_origen_id: input.almacenOrigenId,
        almacen_destino_id: input.almacenDestinoId,
        proveedor_id: input.proveedorId,
        usuario_creador_id: input.usuarioId,
        tipo: input.tipo,
        estado: movimiento_estado.BORRADOR,
        motivo: input.motivo,
        codigo_transferencia: input.codigoTransferencia,
        detalle_movimiento: {
          create: validatedLines,
        },
      },
      include: {
        detalle_movimiento: true,
      },
    });
  }

  async completeMovementInTx(
    tx: Prisma.TransactionClient,
    tenant: TenantContext,
    movimientoId: string,
  ) {
    const mov = await tx.movimiento.findFirst({
      where: { id: movimientoId, negocio_id: tenant.negocioId },
      include: { detalle_movimiento: true },
    });

    if (!mov) {
      throw new NotFoundException('Movimiento no encontrado');
    }

    if (
      mov.estado !== movimiento_estado.BORRADOR &&
      mov.estado !== movimiento_estado.APROBADO
    ) {
      throw new BadRequestException(
        `Solo se pueden completar movimientos en BORRADOR o APROBADO (estado actual: ${mov.estado})`,
      );
    }

    const allowNegative = tenant.config?.permite_stock_negativo ?? false;

    for (const line of mov.detalle_movimiento) {
      if (mov.tipo === movimiento_tipo.ENTRADA_COMPRA) {
        await this.updateWeightedAverageCostInTx(
          tx,
          line.producto_id,
          line.cantidad,
          Number(line.costo_unitario) - Number(line.descuento_unitario),
        );
      }

      let resolvedTransferLotId = line.lote_id;

      if (mov.almacen_origen_id) {
        const originStock = await tx.stock_almacen.findFirst({
          where: {
            almacen_id: mov.almacen_origen_id,
            producto_id: line.producto_id,
            ...(line.lote_id ? { lote_id: line.lote_id } : {}),
          },
          orderBy: { cantidad_actual: 'desc' },
        });

        if (originStock?.lote_id && !resolvedTransferLotId) {
          resolvedTransferLotId = originStock.lote_id;
        }

        await this.adjustStockInTx(tx, {
          almacenId: mov.almacen_origen_id,
          productoId: line.producto_id,
          loteId: resolvedTransferLotId,
          delta: -line.cantidad,
          allowNegative,
        });
      }

      if (mov.almacen_destino_id) {
        await this.adjustStockInTx(tx, {
          almacenId: mov.almacen_destino_id,
          productoId: line.producto_id,
          loteId: resolvedTransferLotId,
          delta: line.cantidad,
          allowNegative: true,
        });
      }
    }

    return tx.movimiento.update({
      where: { id: mov.id },
      data: {
        estado: movimiento_estado.COMPLETADO,
        fecha_aplicacion: new Date(),
      },
      include: {
        detalle_movimiento: {
          include: {
            producto: { select: { id: true, nombre: true, sku: true, codigo_barras: true } },
            producto_lote: { select: { id: true, codigo_lote: true } },
          },
        },
      },
    });
  }

  async cancelMovementInTx(
    tx: Prisma.TransactionClient,
    tenant: TenantContext,
    movimientoId: string,
    motivoAnulacion?: string,
  ) {
    const mov = await tx.movimiento.findFirst({
      where: { id: movimientoId, negocio_id: tenant.negocioId },
      include: { detalle_movimiento: true },
    });

    if (!mov) {
      throw new NotFoundException('Movimiento no encontrado');
    }

    if (mov.estado === movimiento_estado.ANULADO) {
      throw new BadRequestException('El movimiento ya se encuentra anulado');
    }

    if (mov.movimiento_reverso_id) {
      throw new BadRequestException('Un movimiento de reversión no puede anularse');
    }

    if (
      mov.estado === movimiento_estado.BORRADOR ||
      mov.estado === movimiento_estado.APROBADO
    ) {
      const anulado = await tx.movimiento.update({
        where: { id: mov.id },
        data: { estado: movimiento_estado.ANULADO },
      });
      return { movimientoAnulado: anulado, reverso: null };
    }

    // Si estaba COMPLETADO, crear contra-movimiento invirtiendo almacenes origen <-> destino
    const allowNegative = tenant.config?.permite_stock_negativo ?? false;
    const revOrigen = mov.almacen_destino_id;
    const revDestino = mov.almacen_origen_id;

    for (const line of mov.detalle_movimiento) {
      if (revOrigen) {
        await this.adjustStockInTx(tx, {
          almacenId: revOrigen,
          productoId: line.producto_id,
          loteId: line.lote_id,
          delta: -line.cantidad,
          allowNegative,
        });
      }
      if (revDestino) {
        await this.adjustStockInTx(tx, {
          almacenId: revDestino,
          productoId: line.producto_id,
          loteId: line.lote_id,
          delta: line.cantidad,
          allowNegative: true,
        });
      }
    }

    const reverso = await tx.movimiento.create({
      data: {
        negocio_id: mov.negocio_id,
        sucursal_id: mov.sucursal_id,
        almacen_origen_id: revOrigen,
        almacen_destino_id: revDestino,
        proveedor_id: mov.proveedor_id,
        usuario_creador_id: tenant.usuarioId,
        tipo: mov.tipo,
        estado: movimiento_estado.COMPLETADO,
        motivo: motivoAnulacion?.trim()
          ? `REVERSIÓN (${mov.motivo}): ${motivoAnulacion.trim()}`
          : `REVERSIÓN DE MOVIMIENTO: ${mov.motivo}`,
        codigo_transferencia: mov.codigo_transferencia,
        movimiento_reverso_id: mov.id,
        fecha_aplicacion: new Date(),
        detalle_movimiento: {
          create: mov.detalle_movimiento.map((d) => ({
            producto_id: d.producto_id,
            lote_id: d.lote_id,
            cantidad: d.cantidad,
            costo_unitario: d.costo_unitario,
            descuento_unitario: d.descuento_unitario,
          })),
        },
      },
      include: { detalle_movimiento: true },
    });

    const movimientoAnulado = await tx.movimiento.update({
      where: { id: mov.id },
      data: { estado: movimiento_estado.ANULADO },
    });

    return { movimientoAnulado, reverso };
  }

  // ==================== HELPERS INTERNOS ====================

  private validateMovementWarehousesShape(
    tipo: movimiento_tipo,
    origenId: string | null,
    destinoId: string | null,
  ): void {
    switch (tipo) {
      case movimiento_tipo.ENTRADA_COMPRA:
        if (origenId || !destinoId) {
          throw new BadRequestException(
            'ENTRADA_COMPRA requiere almacenDestinoId y almacenOrigenId debe ser nulo',
          );
        }
        break;
      case movimiento_tipo.TRASLADO_INTERNO:
        if (!origenId || !destinoId || origenId === destinoId) {
          throw new BadRequestException(
            'TRASLADO_INTERNO requiere almacenOrigenId y almacenDestinoId distintos',
          );
        }
        break;
      case movimiento_tipo.SALIDA_VENTA:
      case movimiento_tipo.SALIDA_MERMA:
        if (!origenId || destinoId) {
          throw new BadRequestException(
            `${tipo} requiere almacenOrigenId y almacenDestinoId debe ser nulo`,
          );
        }
        break;
      case movimiento_tipo.AJUSTE_INVENTARIO:
        if ((origenId && destinoId) || (!origenId && !destinoId)) {
          throw new BadRequestException(
            'AJUSTE_INVENTARIO requiere exactamente uno de almacenOrigenId (salida) o almacenDestinoId (entrada)',
          );
        }
        break;
    }
  }

  private async adjustStockInTx(
    tx: Prisma.TransactionClient,
    params: {
      almacenId: string;
      productoId: string;
      loteId: string | null;
      delta: number;
      allowNegative: boolean;
    },
  ): Promise<void> {
    let existing = await tx.stock_almacen.findFirst({
      where: {
        almacen_id: params.almacenId,
        producto_id: params.productoId,
        lote_id: params.loteId,
      },
    });

    if (!existing && params.delta < 0) {
      existing = await tx.stock_almacen.findFirst({
        where: {
          almacen_id: params.almacenId,
          producto_id: params.productoId,
          cantidad_actual: { gt: 0 },
        },
        orderBy: { cantidad_actual: 'desc' },
      });
    }

    if (!existing && params.delta > 0 && params.loteId === null) {
      existing = await tx.stock_almacen.findFirst({
        where: {
          almacen_id: params.almacenId,
          producto_id: params.productoId,
        },
        orderBy: { cantidad_actual: 'desc' },
      });
    }

    if (!existing) {
      if (params.delta < 0 && !params.allowNegative) {
        throw new BadRequestException(
          'Stock insuficiente en el almacén de origen (no existe existencia registrada)',
        );
      }

      const codigoExistencia = await this.generateStockCodeInTx(
        tx,
        params.productoId,
        params.loteId,
        params.almacenId,
      );

      await tx.stock_almacen.create({
        data: {
          almacen_id: params.almacenId,
          producto_id: params.productoId,
          lote_id: params.loteId,
          codigo_existencia: codigoExistencia,
          cantidad_actual: params.delta,
          cantidad_reservada: 0,
        },
      });
      return;
    }

    const availableAfter = existing.cantidad_actual - existing.cantidad_reservada + params.delta;
    if (params.delta < 0 && availableAfter < 0 && !params.allowNegative) {
      throw new BadRequestException(
        `Stock insuficiente (disponible: ${existing.cantidad_actual - existing.cantidad_reservada}, requerido: ${Math.abs(params.delta)})`,
      );
    }

    await tx.stock_almacen.update({
      where: { id: existing.id },
      data: {
        cantidad_actual: existing.cantidad_actual + params.delta,
        updated_at: new Date(),
      },
    });
  }

  private async updateWeightedAverageCostInTx(
    tx: Prisma.TransactionClient,
    productoId: string,
    incomingQty: number,
    incomingNetUnitCost: number,
  ): Promise<void> {
    if (incomingQty <= 0 || incomingNetUnitCost < 0) {
      return;
    }

    const producto = await tx.producto.findUniqueOrThrow({ where: { id: productoId } });
    const stockAgg = await tx.stock_almacen.aggregate({
      where: { producto_id: productoId },
      _sum: { cantidad_actual: true },
    });

    const currentStock = Math.max(0, stockAgg._sum.cantidad_actual ?? 0);
    const currentAvg = Number(producto.costo_promedio ?? 0);
    const totalQty = currentStock + incomingQty;
    const newAvg =
      totalQty > 0
        ? (currentStock * currentAvg + incomingQty * incomingNetUnitCost) / totalQty
        : incomingNetUnitCost;

    await tx.producto.update({
      where: { id: productoId },
      data: {
        costo_promedio: Number(newAvg.toFixed(4)),
        updated_at: new Date(),
      },
    });
  }

  private async generateStockCodeInTx(
    tx: Prisma.TransactionClient,
    productoId: string,
    loteId: string | null,
    almacenId: string,
  ): Promise<string> {
    const producto = await tx.producto.findUnique({
      where: { id: productoId },
      select: { sku: true },
    });
    const lote = loteId
      ? await tx.producto_lote.findUnique({
          where: { id: loteId },
          select: { codigo_lote: true },
        })
      : null;

    const skuPart = (producto?.sku || productoId.slice(0, 6))
      .replace(/[^A-Za-z0-9]/g, '')
      .toUpperCase()
      .slice(0, 16);
    const lotePart = (lote?.codigo_lote || 'STD')
      .replace(/[^A-Za-z0-9]/g, '')
      .toUpperCase()
      .slice(0, 16);
    const almPart = almacenId.replace(/-/g, '').toUpperCase().slice(0, 8);

    const base = `${skuPart}-${lotePart}-${almPart}`;
    const clash = await tx.stock_almacen.findUnique({ where: { codigo_existencia: base } });
    if (!clash) {
      return base;
    }

    return `${base}-${Date.now().toString(36).toUpperCase()}`.slice(0, 80);
  }
}

