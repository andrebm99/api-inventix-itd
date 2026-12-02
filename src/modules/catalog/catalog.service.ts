import {
  BadRequestException,
  ConflictException,
  Injectable,
  Logger,
  NotFoundException,
} from '@nestjs/common';
import { Cron } from '@nestjs/schedule';
import { producto_lote_estado } from '@prisma/client';
import { PrismaService } from '../../core/database/prisma.service.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import type {
  CreateCategoriaDto,
  CreateLoteDto,
  CreateProductoDto,
  CreateUnidadMedidaDto,
  ListLotesQueryDto,
  ListProductosQueryDto,
  UpdateCategoriaDto,
  UpdateLoteEstadoDto,
  UpdateProductoDto,
  UpsertUbicacionDto,
} from './dto/catalog.dto.js';

@Injectable()
export class CatalogService {
  private readonly logger = new Logger(CatalogService.name);

  constructor(private readonly prisma: PrismaService) {}

  @Cron('0 1 * * *')
  async handleDailyLotExpirationCron(): Promise<void> {
    this.logger.log('Ejecutando actualización programada de estados de vencimiento de lotes');
    await this.updateExpiredLots();
  }

  async updateExpiredLots(negocioId?: string) {
    const now = new Date();

    const expiredRes = await this.prisma.producto_lote.updateMany({
      where: {
        fecha_vencimiento: { lte: now },
        estado: { notIn: [producto_lote_estado.VENCIDO, producto_lote_estado.AGOTADO] },
        ...(negocioId ? { producto: { negocio_id: negocioId } } : {}),
      },
      data: { estado: producto_lote_estado.VENCIDO },
    });

    const alertLimit = new Date();
    alertLimit.setDate(alertLimit.getDate() + 30);

    const expiringRes = await this.prisma.producto_lote.updateMany({
      where: {
        fecha_vencimiento: { gt: now, lte: alertLimit },
        estado: producto_lote_estado.DISPONIBLE,
        ...(negocioId ? { producto: { negocio_id: negocioId } } : {}),
      },
      data: { estado: producto_lote_estado.POR_VENCER },
    });

    return {
      lotesVencidos: expiredRes.count,
      lotesPorVencer: expiringRes.count,
    };
  }

  // ==================== CATEGORÍAS ====================

  async listCategories(negocioId: string) {
    return this.prisma.categoria.findMany({
      where: { negocio_id: negocioId, deleted_at: null },
      orderBy: { nombre: 'asc' },
    });
  }

  async createCategory(negocioId: string, dto: CreateCategoriaDto) {
    return this.prisma.categoria.create({
      data: {
        negocio_id: negocioId,
        nombre: dto.nombre.trim(),
      },
    });
  }

  async updateCategory(negocioId: string, id: string, dto: UpdateCategoriaDto) {
    const existing = await this.prisma.categoria.findFirst({
      where: { id, negocio_id: negocioId, deleted_at: null },
    });
    if (!existing) {
      throw new NotFoundException('Categoría no encontrada');
    }

    return this.prisma.categoria.update({
      where: { id },
      data: {
        ...(dto.nombre !== undefined ? { nombre: dto.nombre.trim() } : {}),
        ...(dto.activo !== undefined ? { activo: dto.activo } : {}),
      },
    });
  }

  async softDeleteCategory(negocioId: string, id: string) {
    const existing = await this.prisma.categoria.findFirst({
      where: { id, negocio_id: negocioId, deleted_at: null },
    });
    if (!existing) {
      throw new NotFoundException('Categoría no encontrada');
    }

    return this.prisma.categoria.update({
      where: { id },
      data: { activo: false, deleted_at: new Date() },
      select: { id: true, nombre: true, deleted_at: true },
    });
  }

  // ==================== UNIDADES DE MEDIDA ====================

  async listUnits(negocioId: string) {
    return this.prisma.unidad_medida.findMany({
      where: {
        OR: [{ negocio_id: null }, { negocio_id: negocioId }],
      },
      orderBy: { nombre: 'asc' },
    });
  }

  async createUnit(negocioId: string, dto: CreateUnidadMedidaDto) {
    return this.prisma.unidad_medida.create({
      data: {
        negocio_id: negocioId,
        nombre: dto.nombre.trim(),
        simbolo: dto.simbolo.trim().toUpperCase(),
      },
    });
  }

  // ==================== PRODUCTOS ====================

  private formatProductResponse(p: any) {
    if (!p) return p;
    const pol = Array.isArray(p.politica_reposicion) ? p.politica_reposicion[0] : undefined;
    const stockTotal = Array.isArray(p.stock_almacen)
      ? p.stock_almacen.reduce(
          (sum: number, s: any) => sum + Number(s.cantidad_actual || 0),
          0,
        )
      : Number(p.stockTotal ?? 0);

    return {
      ...p,
      precioVenta:
        p.precio_venta_base !== undefined && p.precio_venta_base !== null
          ? Number(p.precio_venta_base)
          : Number(p.precioVenta || 0),
      costoPromedio:
        p.costo_promedio !== undefined && p.costo_promedio !== null
          ? Number(p.costo_promedio)
          : Number(p.costoPromedio || 0),
      codigoBarras: p.codigo_barras ?? p.codigoBarras ?? null,
      categoriaId: p.categoria_id ?? p.categoriaId ?? null,
      unidadMedidaId: p.unidad_medida_id ?? p.unidadMedidaId ?? null,
      manejaLotes: p.maneja_lotes ?? p.manejaLotes ?? false,
      stockMinimo: pol?.stock_seguridad ?? p.stockMinimo ?? 0,
      puntoReorden: pol?.punto_reorden ?? p.puntoReorden ?? 0,
      stockMaximo: pol?.stock_maximo ?? p.stockMaximo ?? 0,
      stockTotal,
    };
  }

  async listProducts(
    negocioId: string,
    filters?: ListProductosQueryDto,
  ) {
    const page = Math.max(1, Number(filters?.page || 1));
    const limit = Math.min(500, Math.max(1, Number(filters?.limit || 10)));
    const offset = (page - 1) * limit;

    const rows: any[] = await this.prisma.$queryRawUnsafe(
      `CALL sp_listar_productos(?, ?, ?, ?, ?, ?, ?, ?, ?, ?);`,
      negocioId,
      filters?.almacenId || null,
      filters?.categoriaId || null,
      filters?.search?.trim() || null,
      filters?.estadoStock || 'TODOS',
      filters?.claseAbc || 'TODOS',
      filters?.activo !== undefined ? (filters.activo ? 1 : 0) : null,
      filters?.ordenarPor || 'NOMBRE_ASC',
      limit,
      offset,
    );

    const totalRegistros = rows.length > 0 ? Number(rows[0].f23 ?? rows[0].total_registros ?? 0) : 0;
    const totalPaginas = Math.ceil(totalRegistros / limit) || 1;

    const data = rows.map((r) => {
      const id = r.f1 ?? r.id;
      const sku = r.f2 ?? r.sku;
      const codigoBarras = r.f3 ?? r.codigo_barras;
      const nombre = r.f4 ?? r.nombre;
      const descripcion = r.f5 ?? r.descripcion;
      const categoriaId = r.f6 ?? r.categoria_id;
      const categoriaNombre = r.f7 ?? r.categoria_nombre;
      const unidadMedidaId = r.f8 ?? r.unidad_medida_id;
      const unidadMedidaNombre = r.f9 ?? r.unidad_medida_nombre;
      const unidadMedidaSimbolo = r.f10 ?? r.unidad_medida_simbolo;
      const manejaLotes = Boolean(r.f11 ?? r.maneja_lotes);
      const activo = Boolean(r.f12 ?? r.activo);
      const costoPromedio = Number(r.f13 ?? r.costo_promedio ?? 0);
      const precioVentaBase = Number(r.f14 ?? r.precio_venta_base ?? 0);
      const margenGananciaPorcentaje = Number(r.f15 ?? r.margen_ganancia_porcentaje ?? 0);
      const stockTotal = Number(r.f16 ?? r.stock_total ?? 0);
      const stockDisponible = Number(r.f17 ?? r.stock_disponible ?? 0);
      const stockSeguridad = Number(r.f18 ?? r.stock_seguridad ?? 0);
      const puntoReorden = Number(r.f19 ?? r.punto_reorden ?? 0);
      const stockMaximo = Number(r.f20 ?? r.stock_maximo ?? 0);
      const claseAbc = r.f21 ?? r.clase_abc ?? 'C';
      const estadoStock = r.f22 ?? r.estado_stock ?? 'DISPONIBLE';

      return {
        filaNro: Number(r.f0 ?? r.fila_nro ?? 1),
        id,
        sku,
        codigoBarras,
        nombre,
        descripcion,
        categoriaId,
        categoria: categoriaId ? { id: categoriaId, nombre: categoriaNombre } : null,
        unidadMedidaId,
        unidadMedida: unidadMedidaId
          ? { id: unidadMedidaId, nombre: unidadMedidaNombre, simbolo: unidadMedidaSimbolo }
          : null,
        manejaLotes,
        activo,
        costoPromedio,
        precioVenta: precioVentaBase,
        precioVentaBase,
        margenGananciaPorcentaje,
        stockTotal,
        stockDisponible,
        stockMinimo: stockSeguridad,
        stockSeguridad,
        puntoReorden,
        stockMaximo,
        claseAbc,
        estadoStock,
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

  async getProduct(negocioId: string, id: string) {
    const producto = await this.prisma.producto.findFirst({
      where: { id, negocio_id: negocioId, deleted_at: null },
      include: {
        categoria: { select: { id: true, nombre: true } },
        unidad_medida: { select: { id: true, nombre: true, simbolo: true } },
        politica_reposicion: {
          select: { stock_seguridad: true, punto_reorden: true, stock_maximo: true },
          take: 1,
        },
        producto_lote: { orderBy: { fecha_vencimiento: 'asc' } },
        producto_ubicacion_almacen: {
          include: {
            almacen: { select: { id: true, nombre: true, tipo: true } },
          },
        },
        producto_proveedor: {
          include: {
            proveedor: { select: { id: true, razon_social: true, ruc: true } },
          },
        },
        stock_almacen: {
          include: {
            almacen: { select: { id: true, nombre: true, tipo: true } },
            producto_lote: { select: { id: true, codigo_lote: true, fecha_vencimiento: true } },
          },
        },
      },
    });

    if (!producto) {
      throw new NotFoundException('Producto no encontrado');
    }

    return this.formatProductResponse(producto);
  }

  async createProduct(tenant: TenantContext, dto: CreateProductoDto) {
    if (dto.manejaLotes && tenant.config?.usa_lotes === false) {
      throw new BadRequestException(
        'El negocio tiene deshabilitado el uso de lotes en su configuración',
      );
    }

    await this.validateCategoryAndUnit(tenant.negocioId, dto.categoriaId, dto.unidadMedidaId);

    const sku = dto.sku?.trim() || null;
    if (sku) {
      const dup = await this.prisma.producto.findFirst({
        where: { negocio_id: tenant.negocioId, sku },
      });
      if (dup) {
        throw new ConflictException(`Ya existe un producto con el SKU "${sku}"`);
      }
    }

    const codigoBarras = dto.codigoBarras?.trim() || null;
    if (codigoBarras) {
      const dupBarcode = await this.prisma.producto.findFirst({
        where: { negocio_id: tenant.negocioId, codigo_barras: codigoBarras, deleted_at: null },
      });
      if (dupBarcode) {
        throw new ConflictException(
          `Ya existe un producto activo con el código de barras "${codigoBarras}"`,
        );
      }
    }

    const finalPrecioVenta = dto.precioVentaBase ?? dto.precioVenta;
    if (finalPrecioVenta === undefined) {
      throw new BadRequestException('El precio de venta es obligatorio');
    }

    const created = await this.prisma.producto.create({
      data: {
        negocio_id: tenant.negocioId,
        categoria_id: dto.categoriaId ?? null,
        unidad_medida_id: dto.unidadMedidaId ?? null,
        sku,
        codigo_barras: dto.codigoBarras?.trim() ?? null,
        nombre: dto.nombre.trim(),
        descripcion: dto.descripcion?.trim() ?? null,
        costo_promedio: dto.costoPromedio ?? 0,
        precio_venta_base: finalPrecioVenta,
        maneja_lotes: dto.manejaLotes ?? false,
      },
      include: {
        categoria: { select: { id: true, nombre: true } },
        unidad_medida: { select: { id: true, nombre: true, simbolo: true } },
      },
    });

    if (dto.stockMinimo !== undefined || dto.puntoReorden !== undefined || dto.stockMaximo !== undefined) {
      const defaultAlmacen = await this.prisma.almacen.findFirst({
        where: { sucursal: { negocio_id: tenant.negocioId }, activo: true },
        orderBy: { created_at: 'asc' },
      });
      if (defaultAlmacen) {
        await this.prisma.politica_reposicion.upsert({
          where: {
            producto_id_almacen_id: {
              producto_id: created.id,
              almacen_id: defaultAlmacen.id,
            },
          },
          create: {
            producto_id: created.id,
            almacen_id: defaultAlmacen.id,
            stock_seguridad: dto.stockMinimo ?? 0,
            punto_reorden: dto.puntoReorden ?? 0,
            stock_maximo: dto.stockMaximo ?? 0,
          },
          update: {
            stock_seguridad: dto.stockMinimo,
            punto_reorden: dto.puntoReorden,
            stock_maximo: dto.stockMaximo,
          },
        });
      }
    }

    return this.formatProductResponse(created);
  }

  async updateProduct(tenant: TenantContext, id: string, dto: UpdateProductoDto) {
    await this.getProductBasic(tenant.negocioId, id);

    if (dto.manejaLotes && tenant.config?.usa_lotes === false) {
      throw new BadRequestException(
        'El negocio tiene deshabilitado el uso de lotes en su configuración',
      );
    }

    await this.validateCategoryAndUnit(tenant.negocioId, dto.categoriaId, dto.unidadMedidaId);

    const sku = dto.sku?.trim();
    if (sku) {
      const dup = await this.prisma.producto.findFirst({
        where: {
          negocio_id: tenant.negocioId,
          sku,
          id: { not: id },
        },
      });
      if (dup) {
        throw new ConflictException(`Ya existe otro producto con el SKU "${sku}"`);
      }
    }

    const codigoBarras = dto.codigoBarras !== undefined ? dto.codigoBarras.trim() || null : undefined;
    if (codigoBarras) {
      const dupBarcode = await this.prisma.producto.findFirst({
        where: {
          negocio_id: tenant.negocioId,
          codigo_barras: codigoBarras,
          deleted_at: null,
          id: { not: id },
        },
      });
      if (dupBarcode) {
        throw new ConflictException(
          `Ya existe otro producto activo con el código de barras "${codigoBarras}"`,
        );
      }
    }

    const finalPrecioVenta = dto.precioVentaBase !== undefined ? dto.precioVentaBase : dto.precioVenta;

    const updated = await this.prisma.producto.update({
      where: { id },
      data: {
        ...(dto.categoriaId !== undefined ? { categoria_id: dto.categoriaId } : {}),
        ...(dto.unidadMedidaId !== undefined ? { unidad_medida_id: dto.unidadMedidaId } : {}),
        ...(dto.sku !== undefined ? { sku: sku || null } : {}),
        ...(dto.codigoBarras !== undefined ? { codigo_barras: dto.codigoBarras.trim() } : {}),
        ...(dto.nombre !== undefined ? { nombre: dto.nombre.trim() } : {}),
        ...(dto.descripcion !== undefined ? { descripcion: dto.descripcion.trim() } : {}),
        ...(finalPrecioVenta !== undefined ? { precio_venta_base: finalPrecioVenta } : {}),
        ...(dto.costoPromedio !== undefined ? { costo_promedio: dto.costoPromedio } : {}),
        ...(dto.manejaLotes !== undefined ? { maneja_lotes: dto.manejaLotes } : {}),
        ...(dto.activo !== undefined ? { activo: dto.activo } : {}),
        updated_at: new Date(),
      },
      include: {
        categoria: { select: { id: true, nombre: true } },
        unidad_medida: { select: { id: true, nombre: true, simbolo: true } },
      },
    });

    if (dto.stockMinimo !== undefined || dto.puntoReorden !== undefined || dto.stockMaximo !== undefined) {
      const defaultAlmacen = await this.prisma.almacen.findFirst({
        where: { sucursal: { negocio_id: tenant.negocioId }, activo: true },
        orderBy: { created_at: 'asc' },
      });
      if (defaultAlmacen) {
        await this.prisma.politica_reposicion.upsert({
          where: {
            producto_id_almacen_id: {
              producto_id: id,
              almacen_id: defaultAlmacen.id,
            },
          },
          create: {
            producto_id: id,
            almacen_id: defaultAlmacen.id,
            stock_seguridad: dto.stockMinimo ?? 0,
            punto_reorden: dto.puntoReorden ?? 0,
            stock_maximo: dto.stockMaximo ?? 0,
          },
          update: {
            ...(dto.stockMinimo !== undefined ? { stock_seguridad: dto.stockMinimo } : {}),
            ...(dto.puntoReorden !== undefined ? { punto_reorden: dto.puntoReorden } : {}),
            ...(dto.stockMaximo !== undefined ? { stock_maximo: dto.stockMaximo } : {}),
          },
        });
      }
    }

    return this.formatProductResponse(updated);
  }

  async softDeleteProduct(negocioId: string, id: string) {
    await this.getProductBasic(negocioId, id);

    const stockSum = await this.prisma.stock_almacen.aggregate({
      where: { producto_id: id },
      _sum: { cantidad_actual: true },
    });
    const totalStock = stockSum._sum.cantidad_actual ?? 0;
    if (totalStock > 0) {
      throw new BadRequestException(
        `No se puede eliminar el producto porque aún cuenta con ${totalStock} unidades en existencia en los almacenes`,
      );
    }

    return this.prisma.producto.update({
      where: { id },
      data: {
        activo: false,
        deleted_at: new Date(),
        updated_at: new Date(),
      },
      select: { id: true, nombre: true, deleted_at: true },
    });
  }

  // ==================== LOTES ====================

  async listLots(negocioId: string, filters?: ListLotesQueryDto) {
    const page = Math.max(1, Number(filters?.page) || 1);
    const limit = Math.max(1, Math.min(100, Number(filters?.limit) || 10));
    const offset = (page - 1) * limit;

    const rows = await this.prisma.$queryRawUnsafe<any[]>(
      'CALL sp_listar_lotes(?, ?, ?, ?, ?, ?, ?, ?)',
      negocioId,
      filters?.almacenId || null,
      filters?.productoId || null,
      filters?.estado || 'TODOS',
      filters?.search?.trim() || null,
      filters?.ordenarPor || 'FEFO_ASC',
      limit,
      offset,
    );

    const totalRegistros = rows.length > 0 ? Number(rows[0].f21 ?? rows[0].total_registros ?? 0) : 0;
    const totalPaginas = Math.ceil(totalRegistros / limit) || 1;

    const data = rows.map((r) => {
      let almacenesDetalle = [];
      const rawAlmacenes = r.f20 ?? r.almacenes_detalle_json;
      if (rawAlmacenes) {
        try {
          almacenesDetalle = typeof rawAlmacenes === 'string' ? JSON.parse(rawAlmacenes) : rawAlmacenes;
        } catch {
          almacenesDetalle = [];
        }
      }

      const id = r.f1 ?? r.id;
      const productoId = r.f2 ?? r.producto_id;
      const productoNombre = r.f3 ?? r.producto_nombre;
      const productoSku = r.f4 ?? r.producto_sku;
      const productoCodigoBarras = r.f5 ?? r.producto_codigo_barras;
      const categoriaNombre = r.f6 ?? r.categoria_nombre;
      const unidadMedidaSimbolo = r.f7 ?? r.unidad_medida_simbolo;
      const codigoLote = r.f8 ?? r.codigo_lote;
      const fechaFabricacion = r.f9 ?? r.fecha_fabricacion;
      const fechaVencimiento = r.f10 ?? r.fecha_vencimiento;
      const diasRestantes =
        r.f11 !== undefined && r.f11 !== null
          ? Number(r.f11)
          : r.dias_restantes !== undefined && r.dias_restantes !== null
            ? Number(r.dias_restantes)
            : null;
      const costoUnitario = Number(r.f12 ?? r.costo_unitario ?? 0);
      const precioVenta = Number(r.f13 ?? r.precio_venta ?? 0);
      const cantidadActual = Number(r.f14 ?? r.cantidad_actual ?? 0);
      const cantidadReservada = Number(r.f15 ?? r.cantidad_reservada ?? 0);
      const cantidadDisponible = Number(r.f16 ?? r.cantidad_disponible ?? 0);
      const estadoSanitario = r.f17 ?? r.estado_sanitario;
      const estadoCalculado = r.f18 ?? r.estado_calculado;
      const almacenResumenNombre = r.f19 ?? r.almacen_resumen_nombre;

      return {
        filaNro: Number(r.f0 ?? r.fila_nro ?? 1),
        id,
        productoId,
        productoNombre,
        productoSku,
        productoCodigoBarras,
        categoriaNombre,
        unidadMedidaSimbolo,
        codigoLote,
        fechaFabricacion,
        fechaVencimiento,
        diasRestantes,
        costoUnitario,
        precioVenta,
        cantidadActual,
        cantidadReservada,
        cantidadDisponible,
        estadoSanitario,
        estadoCalculado,
        almacenResumenNombre,
        almacenesDetalle,
        // Compatibilidad con entidades originales producto_lote
        codigo_lote: codigoLote,
        fecha_fabricacion: fechaFabricacion,
        fecha_vencimiento: fechaVencimiento,
        estado: estadoSanitario,
        costo_unitario: costoUnitario,
        producto: {
          id: productoId,
          nombre: productoNombre,
          sku: productoSku,
        },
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

  async listExpiringLots(tenant: TenantContext, overrideDias?: number) {
    const dias = overrideDias ?? tenant.config?.dias_alerta_vencimiento ?? 30;
    const limitDate = new Date();
    limitDate.setDate(limitDate.getDate() + dias);

    return this.prisma.producto_lote.findMany({
      where: {
        producto: {
          negocio_id: tenant.negocioId,
          deleted_at: null,
        },
        fecha_vencimiento: { lte: limitDate },
        estado: { in: [producto_lote_estado.DISPONIBLE, producto_lote_estado.POR_VENCER] },
      },
      include: {
        producto: { select: { id: true, nombre: true, sku: true } },
      },
      orderBy: { fecha_vencimiento: 'asc' },
    });
  }

  async createLot(tenant: TenantContext, dto: CreateLoteDto) {
    if (tenant.config?.usa_lotes === false) {
      throw new BadRequestException(
        'El negocio tiene deshabilitado el uso de lotes en su configuración',
      );
    }

    const producto = await this.getProductBasic(tenant.negocioId, dto.productoId);
    if (!producto.maneja_lotes) {
      throw new BadRequestException(
        'Este producto está configurado sin manejo de lotes (maneja_lotes = false)',
      );
    }

    const codigoLote = dto.codigoLote.trim();
    const dup = await this.prisma.producto_lote.findUnique({
      where: {
        producto_id_codigo_lote: {
          producto_id: dto.productoId,
          codigo_lote: codigoLote,
        },
      },
    });
    if (dup) {
      throw new ConflictException(`El lote "${codigoLote}" ya existe para este producto`);
    }

    return this.prisma.producto_lote.create({
      data: {
        producto_id: dto.productoId,
        codigo_lote: codigoLote,
        fecha_fabricacion: dto.fechaFabricacion ? new Date(dto.fechaFabricacion) : null,
        fecha_vencimiento: new Date(dto.fechaVencimiento),
        estado: dto.estado ?? producto_lote_estado.DISPONIBLE,
      },
    });
  }

  async updateLotStatus(negocioId: string, lotId: string, dto: UpdateLoteEstadoDto) {
    const lote = await this.prisma.producto_lote.findFirst({
      where: {
        id: lotId,
        producto: { negocio_id: negocioId, deleted_at: null },
      },
    });

    if (!lote) {
      throw new NotFoundException('Lote no encontrado');
    }

    return this.prisma.producto_lote.update({
      where: { id: lotId },
      data: { estado: dto.estado },
    });
  }

  // ==================== UBICACIÓN ESPACIAL ====================

  async listLocations(negocioId: string, filters?: { almacenId?: string; productoId?: string }) {
    return this.prisma.producto_ubicacion_almacen.findMany({
      where: {
        producto: { negocio_id: negocioId, deleted_at: null },
        almacen: { deleted_at: null, sucursal: { negocio_id: negocioId, deleted_at: null } },
        ...(filters?.almacenId ? { almacen_id: filters.almacenId } : {}),
        ...(filters?.productoId ? { producto_id: filters.productoId } : {}),
      },
      include: {
        producto: { select: { id: true, nombre: true, sku: true, codigo_barras: true } },
        almacen: { select: { id: true, nombre: true, tipo: true } },
      },
      orderBy: [{ pasillo: 'asc' }, { estante: 'asc' }],
    });
  }

  async upsertLocation(negocioId: string, dto: UpsertUbicacionDto) {
    await this.getProductBasic(negocioId, dto.productoId);

    const almacen = await this.prisma.almacen.findFirst({
      where: {
        id: dto.almacenId,
        deleted_at: null,
        sucursal: { negocio_id: negocioId, deleted_at: null },
      },
    });
    if (!almacen) {
      throw new NotFoundException('Almacén no encontrado en este negocio');
    }

    return this.prisma.producto_ubicacion_almacen.upsert({
      where: {
        producto_id_almacen_id: {
          producto_id: dto.productoId,
          almacen_id: dto.almacenId,
        },
      },
      update: {
        ...(dto.pasillo !== undefined ? { pasillo: dto.pasillo.trim() } : {}),
        ...(dto.estante !== undefined ? { estante: dto.estante.trim() } : {}),
        ...(dto.coordenadaX !== undefined ? { coordenada_x: dto.coordenadaX } : {}),
        ...(dto.coordenadaY !== undefined ? { coordenada_y: dto.coordenadaY } : {}),
        ...(dto.zonaRotulo !== undefined ? { zona_rotulo: dto.zonaRotulo.trim() } : {}),
      },
      create: {
        producto_id: dto.productoId,
        almacen_id: dto.almacenId,
        pasillo: dto.pasillo?.trim() ?? null,
        estante: dto.estante?.trim() ?? null,
        coordenada_x: dto.coordenadaX ?? 0,
        coordenada_y: dto.coordenadaY ?? 0,
        zona_rotulo: dto.zonaRotulo?.trim() ?? null,
      },
      include: {
        producto: { select: { id: true, nombre: true, sku: true } },
        almacen: { select: { id: true, nombre: true, tipo: true } },
      },
    });
  }

  // ==================== HELPERS ====================

  private async getProductBasic(negocioId: string, id: string) {
    const producto = await this.prisma.producto.findFirst({
      where: { id, negocio_id: negocioId, deleted_at: null },
    });
    if (!producto) {
      throw new NotFoundException('Producto no encontrado');
    }
    return producto;
  }

  private async validateCategoryAndUnit(
    negocioId: string,
    categoriaId?: string,
    unidadMedidaId?: string,
  ): Promise<void> {
    if (categoriaId) {
      const cat = await this.prisma.categoria.findFirst({
        where: { id: categoriaId, negocio_id: negocioId, deleted_at: null },
      });
      if (!cat) {
        throw new NotFoundException('La categoría no existe en este negocio');
      }
    }

    if (unidadMedidaId) {
      const unit = await this.prisma.unidad_medida.findFirst({
        where: {
          id: unidadMedidaId,
          OR: [{ negocio_id: null }, { negocio_id: negocioId }],
        },
      });
      if (!unit) {
        throw new NotFoundException('La unidad de medida no es válida para este negocio');
      }
    }
  }
}

