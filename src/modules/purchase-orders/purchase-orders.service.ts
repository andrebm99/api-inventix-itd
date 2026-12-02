import {
  BadRequestException,
  Injectable,
  NotFoundException,
} from '@nestjs/common';
import { detalle_orden_compra_origen, orden_compra_estado, Prisma } from '@prisma/client';
import { PrismaService } from '../../core/database/prisma.service.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import {
  AddItemToOrderDto,
  ListPurchaseOrdersQueryDto,
  UpdateItemCostDto,
  UpdateItemQuantityDto,
  UpdateItemSupplierDto,
  UpdatePurchaseOrderStatusDto,
} from './dto/purchase-order.dto.js';

@Injectable()
export class PurchaseOrdersService {
  constructor(private readonly prisma: PrismaService) {}

  /**
   * 1. Listar órdenes con paginación y ordenamiento según página
   */
  async listOrders(negocioId: string, query?: ListPurchaseOrdersQueryDto) {
    const page = Math.max(1, Number(query?.page) || 1);
    const limit = Math.max(1, Math.min(500, Number(query?.limit) || 10));
    const skip = (page - 1) * limit;

    const where: Prisma.orden_compraWhereInput = {
      negocio_id: negocioId,
      ...(query?.sucursalId ? { sucursal_id: query.sucursalId } : {}),
      ...(query?.estado ? { estado: query.estado } : {}),
      ...(query?.fechaDesde || query?.fechaHasta
        ? {
            fecha_planificacion: {
              ...(query.fechaDesde ? { gte: new Date(query.fechaDesde) } : {}),
              ...(query.fechaHasta ? { lte: new Date(query.fechaHasta) } : {}),
            },
          }
        : {}),
      ...(query?.search?.trim()
        ? {
            OR: [
              { codigo_orden: { contains: query.search.trim() } },
              { observaciones: { contains: query.search.trim() } },
            ],
          }
        : {}),
    };

    let orderBy: Prisma.orden_compraOrderByWithRelationInput = { fecha_planificacion: 'desc' };
    if (query?.ordenarPor === 'FECHA_ASC') orderBy = { fecha_planificacion: 'asc' };
    else if (query?.ordenarPor === 'CODIGO_ASC') orderBy = { codigo_orden: 'asc' };
    else if (query?.ordenarPor === 'CODIGO_DESC') orderBy = { codigo_orden: 'desc' };

    const [totalRegistros, orders] = await Promise.all([
      this.prisma.orden_compra.count({ where }),
      this.prisma.orden_compra.findMany({
        where,
        skip,
        take: limit,
        orderBy: [orderBy, { created_at: 'desc' }],
        include: {
          sucursal: { select: { id: true, nombre: true } },
          usuario: { select: { id: true, nombre: true, correo: true } },
          detalle_orden_compra: {
            select: {
              id: true,
              cantidad_sugerida: true,
              costo_unitario_estimado: true,
              subtotal_estimado: true,
              proveedor_sugerido_id: true,
              origen: true,
            },
          },
        },
      }),
    ]);

    const totalPaginas = Math.ceil(totalRegistros / limit) || 1;

    // Resumen consolidado por orden
    const data = orders.map((o) => {
      const itemsCount = o.detalle_orden_compra.length;
      const totalUnidades = o.detalle_orden_compra.reduce((acc, d) => acc + d.cantidad_sugerida, 0);
      const montoTotalEstimado = o.detalle_orden_compra.reduce(
        (acc, d) => acc + (d.cantidad_sugerida * Number(d.costo_unitario_estimado || 0)),
        0,
      );
      const proveedoresSet = new Set(
        o.detalle_orden_compra.map((d) => d.proveedor_sugerido_id).filter(Boolean),
      );

      return {
        id: o.id,
        codigoOrden: o.codigo_orden,
        fechaPlanificacion: o.fecha_planificacion,
        estado: o.estado,
        observaciones: o.observaciones,
        sucursal: o.sucursal,
        usuarioCreador: o.usuario,
        createdAt: o.created_at,
        updatedAt: o.updated_at,
        metricas: {
          totalItems: itemsCount,
          totalUnidades,
          montoTotalEstimado: Number(montoTotalEstimado.toFixed(2)),
          totalProveedoresDistintos: proveedoresSet.size,
        },
      };
    });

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

  /**
   * 2. Detalle de la orden: Productos afines agrupados por Proveedor Sugerido
   */
  async getOrderDetail(negocioId: string, orderId: string) {
    const order = await this.prisma.orden_compra.findFirst({
      where: { id: orderId, negocio_id: negocioId },
      include: {
        sucursal: { select: { id: true, nombre: true } },
        usuario: { select: { id: true, nombre: true, correo: true } },
        detalle_orden_compra: {
          include: {
            producto: {
              select: {
                id: true,
                nombre: true,
                sku: true,
                codigo_barras: true,
                costo_promedio: true,
                precio_venta_base: true,
                categoria: { select: { id: true, nombre: true } },
                unidad_medida: { select: { id: true, nombre: true, simbolo: true } },
              },
            },
            proveedor: {
              select: {
                id: true,
                razon_social: true,
                ruc: true,
                telefono: true,
                correo: true,
                lead_time_promedio_dias: true,
              },
            },
            recomendacion_reposicion_ia: {
              select: {
                id: true,
                confianza_modelo: true,
                motivo_explicacion: true,
                fecha_generacion: true,
              },
            },
          },
          orderBy: [{ created_at: 'asc' }],
        },
      },
    });

    if (!order) {
      throw new NotFoundException('Orden de compra no encontrada');
    }

    // Agrupamiento por Proveedor Sugerido
    const providerGroupsMap = new Map<string, {
      proveedor: {
        id: string | null;
        razonSocial: string;
        ruc: string | null;
        telefono: string | null;
        correo: string | null;
        leadTimeDias: number | null;
      };
      items: any[];
      subtotalGrupo: number;
      totalUnidadesGrupo: number;
    }>();

    let totalGeneralEstimado = 0;
    let totalUnidadesGeneral = 0;

    for (const item of order.detalle_orden_compra) {
      const provKey = item.proveedor_sugerido_id || 'SIN_PROVEEDOR';
      const itemSubtotal = item.cantidad_sugerida * Number(item.costo_unitario_estimado);
      totalGeneralEstimado += itemSubtotal;
      totalUnidadesGeneral += item.cantidad_sugerida;

      if (!providerGroupsMap.has(provKey)) {
        providerGroupsMap.set(provKey, {
          proveedor: item.proveedor
            ? {
                id: item.proveedor.id,
                razonSocial: item.proveedor.razon_social,
                ruc: item.proveedor.ruc,
                telefono: item.proveedor.telefono,
                correo: item.proveedor.correo,
                leadTimeDias: item.proveedor.lead_time_promedio_dias,
              }
            : {
                id: null,
                razonSocial: 'Sin Proveedor Asignado',
                ruc: null,
                telefono: null,
                correo: null,
                leadTimeDias: null,
              },
          items: [],
          subtotalGrupo: 0,
          totalUnidadesGrupo: 0,
        });
      }

      const group = providerGroupsMap.get(provKey)!;
      group.subtotalGrupo += itemSubtotal;
      group.totalUnidadesGrupo += item.cantidad_sugerida;

      group.items.push({
        id: item.id,
        productoId: item.producto_id,
        productoNombre: item.producto.nombre,
        productoSku: item.producto.sku,
        productoCodigoBarras: item.producto.codigo_barras,
        categoriaNombre: item.producto.categoria?.nombre || 'General',
        unidadMedida: item.producto.unidad_medida?.simbolo || 'UND',
        cantidadSugerida: item.cantidad_sugerida,
        costoUnitarioEstimado: Number(item.costo_unitario_estimado),
        subtotalEstimado: Number(itemSubtotal.toFixed(2)),
        origen: item.origen,
        recomendacionIa: item.recomendacion_reposicion_ia
          ? {
              id: item.recomendacion_reposicion_ia.id,
              confianza: Number(item.recomendacion_reposicion_ia.confianza_modelo || 0),
              motivo: item.recomendacion_reposicion_ia.motivo_explicacion,
            }
          : null,
        notas: item.notas,
        createdAt: item.created_at,
      });
    }

    return {
      id: order.id,
      codigoOrden: order.codigo_orden,
      fechaPlanificacion: order.fecha_planificacion,
      estado: order.estado,
      observaciones: order.observaciones,
      sucursal: order.sucursal,
      usuarioCreador: order.usuario,
      createdAt: order.created_at,
      updatedAt: order.updated_at,
      resumen: {
        totalItems: order.detalle_orden_compra.length,
        totalUnidades: totalUnidadesGeneral,
        montoTotalEstimado: Number(totalGeneralEstimado.toFixed(2)),
        totalGruposProveedores: providerGroupsMap.size,
      },
      gruposPorProveedor: Array.from(providerGroupsMap.values()).map((g) => ({
        ...g,
        subtotalGrupo: Number(g.subtotalGrupo.toFixed(2)),
      })),
      itemsPlano: order.detalle_orden_compra.map((d) => ({
        id: d.id,
        productoId: d.producto_id,
        productoNombre: d.producto.nombre,
        productoSku: d.producto.sku,
        proveedorId: d.proveedor_sugerido_id,
        proveedorNombre: d.proveedor?.razon_social || 'Sin Proveedor',
        cantidadSugerida: d.cantidad_sugerida,
        costoUnitarioEstimado: Number(d.costo_unitario_estimado),
        subtotalEstimado: Number((d.cantidad_sugerida * Number(d.costo_unitario_estimado)).toFixed(2)),
        origen: d.origen,
      })),
    };
  }

  /**
   * 3. Cambio de estado de la orden (PENDIENTE, APROBADA, PROCESADA, CANCELADA)
   */
  async updateOrderStatus(
    tenant: TenantContext,
    orderId: string,
    dto: UpdatePurchaseOrderStatusDto,
  ) {
    const order = await this.prisma.orden_compra.findFirst({
      where: { id: orderId, negocio_id: tenant.negocioId },
    });

    if (!order) {
      throw new NotFoundException('Orden de compra no encontrada');
    }

    // Regla de negocio: Si ya está PROCESADA o CANCELADA, no se puede alterar arbitrariamente
    if (order.estado === orden_compra_estado.PROCESADA) {
      throw new BadRequestException('La orden ya fue procesada y no puede cambiar de estado.');
    }

    return this.prisma.orden_compra.update({
      where: { id: orderId },
      data: {
        estado: dto.estado,
        observaciones: dto.observaciones ?? order.observaciones,
      },
    });
  }

  /**
   * 4. Cambio de proveedor dentro de los productos (detalle)
   */
  async updateItemSupplier(
    tenant: TenantContext,
    orderId: string,
    itemId: string,
    dto: UpdateItemSupplierDto,
  ) {
    const item = await this.validateItemBelongsToOrder(tenant.negocioId, orderId, itemId);

    if (dto.proveedorId) {
      const prov = await this.prisma.proveedor.findFirst({
        where: { id: dto.proveedorId, negocio_id: tenant.negocioId, deleted_at: null, activo: true },
      });
      if (!prov) {
        throw new NotFoundException('El proveedor especificado no existe o no está activo.');
      }
    }

    return this.prisma.detalle_orden_compra.update({
      where: { id: itemId },
      data: {
        proveedor_sugerido_id: dto.proveedorId ?? null,
      },
    });
  }

  /**
   * 5. Cambio de cantidades de los productos (detalle)
   */
  async updateItemQuantity(
    tenant: TenantContext,
    orderId: string,
    itemId: string,
    dto: UpdateItemQuantityDto,
  ) {
    await this.validateItemBelongsToOrder(tenant.negocioId, orderId, itemId);

    return this.prisma.detalle_orden_compra.update({
      where: { id: itemId },
      data: {
        cantidad_sugerida: dto.cantidadSugerida,
      },
    });
  }

  /**
   * 6. Cambio de costo de los productos (detalle)
   */
  async updateItemCost(
    tenant: TenantContext,
    orderId: string,
    itemId: string,
    dto: UpdateItemCostDto,
  ) {
    await this.validateItemBelongsToOrder(tenant.negocioId, orderId, itemId);

    return this.prisma.detalle_orden_compra.update({
      where: { id: itemId },
      data: {
        costo_unitario_estimado: dto.costoUnitarioEstimado,
      },
    });
  }

  /**
   * 7. Agregar producto/sugerencia a la Orden de Compra PENDIENTE del día (o crearla si no existe)
   */
  async addItemToActiveOrder(tenant: TenantContext, dto: AddItemToOrderDto) {
    const product = await this.prisma.producto.findFirst({
      where: { id: dto.productoId, negocio_id: tenant.negocioId, deleted_at: null },
      include: {
        producto_proveedor: {
          where: { es_preferente: true },
          take: 1,
        },
      },
    });

    if (!product) {
      throw new NotFoundException('El producto a incluir en la orden no existe');
    }

    // Determinar sucursal
    let sucursalId = dto.sucursalId;
    if (!sucursalId) {
      const defaultBranch = await this.prisma.sucursal.findFirst({
        where: { negocio_id: tenant.negocioId, deleted_at: null },
        orderBy: { created_at: 'asc' },
      });
      if (!defaultBranch) {
        throw new NotFoundException('No se encontró sucursal activa en el negocio');
      }
      sucursalId = defaultBranch.id;
    }

    // Buscar una orden PENDIENTE activa para hoy o la más reciente en estado PENDIENTE
    const today = new Date();
    today.setHours(0, 0, 0, 0);

    let activeOrder = await this.prisma.orden_compra.findFirst({
      where: {
        negocio_id: tenant.negocioId,
        sucursal_id: sucursalId,
        estado: orden_compra_estado.PENDIENTE,
      },
      orderBy: { created_at: 'desc' },
    });

    if (!activeOrder) {
      // Generar correlativo amigable
      const countTotal = await this.prisma.orden_compra.count({
        where: { negocio_id: tenant.negocioId },
      });
      const orderCode = `OC-${String(countTotal + 1).padStart(4, '0')}`;

      activeOrder = await this.prisma.orden_compra.create({
        data: {
          negocio_id: tenant.negocioId,
          sucursal_id: sucursalId,
          codigo_orden: orderCode,
          fecha_planificacion: new Date(),
          estado: orden_compra_estado.PENDIENTE,
          usuario_creador_id: tenant.usuarioId,
          observaciones: 'Planificación de órdenes generada por sugerencias operativas/IA',
        },
      });
    }

    // Determinar costo unitario estimado
    const costoEstimado =
      dto.costoUnitarioEstimado !== undefined && dto.costoUnitarioEstimado !== null
        ? Number(dto.costoUnitarioEstimado)
        : product.producto_proveedor?.[0]?.costo_compra
          ? Number(product.producto_proveedor[0].costo_compra)
          : Number(product.costo_promedio || 0);

    // Determinar proveedor sugerido
    const proveedorId =
      dto.proveedorId ||
      product.producto_proveedor?.[0]?.proveedor_id ||
      null;

    // Verificar si el producto ya está en esta orden pendiente con el mismo proveedor
    const existingItem = await this.prisma.detalle_orden_compra.findFirst({
      where: {
        orden_compra_id: activeOrder.id,
        producto_id: dto.productoId,
        proveedor_sugerido_id: proveedorId,
      },
    });

    let detalleCreadoOActualizado;
    if (existingItem) {
      const nuevaCantidad = existingItem.cantidad_sugerida + dto.cantidadSugerida;
      detalleCreadoOActualizado = await this.prisma.detalle_orden_compra.update({
        where: { id: existingItem.id },
        data: {
          cantidad_sugerida: nuevaCantidad,
          costo_unitario_estimado: costoEstimado,
          subtotal_estimado: nuevaCantidad * costoEstimado,
          notas: dto.notas ?? existingItem.notas,
        },
      });
    } else {
      detalleCreadoOActualizado = await this.prisma.detalle_orden_compra.create({
        data: {
          orden_compra_id: activeOrder.id,
          producto_id: dto.productoId,
          proveedor_sugerido_id: proveedorId,
          cantidad_sugerida: dto.cantidadSugerida,
          costo_unitario_estimado: costoEstimado,
          subtotal_estimado: dto.cantidadSugerida * costoEstimado,
          origen: (dto.origen as detalle_orden_compra_origen) || detalle_orden_compra_origen.MANUAL,
          recomendacion_ia_id: dto.recomendacionIaId || null,
          notas: dto.notas || null,
        },
      });
    }

    return {
      ordenCompraId: activeOrder.id,
      codigoOrden: activeOrder.codigo_orden,
      estado: activeOrder.estado,
      item: detalleCreadoOActualizado,
    };
  }

  /**
   * Helper privado de validación de pertenencia e inmutabilidad
   */
  private async validateItemBelongsToOrder(negocioId: string, orderId: string, itemId: string) {
    const item = await this.prisma.detalle_orden_compra.findFirst({
      where: {
        id: itemId,
        orden_compra_id: orderId,
        orden_compra: { negocio_id: negocioId },
      },
      include: {
        orden_compra: true,
      },
    });

    if (!item) {
      throw new NotFoundException('El producto no pertenece a la orden indicada o no existe.');
    }

    if (item.orden_compra.estado === orden_compra_estado.PROCESADA) {
      throw new BadRequestException('No se pueden modificar productos de una orden ya procesada.');
    }

    return item;
  }
}
