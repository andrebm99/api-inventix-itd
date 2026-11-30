import { BadRequestException, Injectable, NotFoundException } from '@nestjs/common';
import type { almacen_tipo } from '@prisma/client';
import { PrismaService } from '../../core/database/prisma.service.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import type { CreateAlmacenDto, UpdateAlmacenDto } from './dto/almacen.dto.js';

@Injectable()
export class AlmacenService {
  constructor(private readonly prisma: PrismaService) {}

  async findAll(negocioId: string, filters?: { sucursalId?: string; tipo?: almacen_tipo }) {
    return this.prisma.almacen.findMany({
      where: {
        deleted_at: null,
        sucursal: {
          negocio_id: negocioId,
          deleted_at: null,
        },
        ...(filters?.sucursalId ? { sucursal_id: filters.sucursalId } : {}),
        ...(filters?.tipo ? { tipo: filters.tipo } : {}),
      },
      include: {
        sucursal: {
          select: {
            id: true,
            nombre: true,
          },
        },
      },
      orderBy: { created_at: 'asc' },
    });
  }

  async findOne(negocioId: string, id: string) {
    const almacen = await this.prisma.almacen.findFirst({
      where: {
        id,
        deleted_at: null,
        sucursal: {
          negocio_id: negocioId,
          deleted_at: null,
        },
      },
      include: {
        sucursal: {
          select: {
            id: true,
            nombre: true,
          },
        },
      },
    });

    if (!almacen) {
      throw new NotFoundException('Almacén no encontrado');
    }

    return almacen;
  }

  async getExistenciasPaginadas(
    negocioId: string,
    almacenId: string,
    params?: {
      search?: string;
      estado?: string;
      ordenarPor?: string;
      page?: number;
      limit?: number;
    },
  ) {
    await this.findOne(negocioId, almacenId);

    const page = Math.max(1, Number(params?.page || 1));
    const limit = Math.min(500, Math.max(1, Number(params?.limit || 10)));
    const offset = (page - 1) * limit;

    const search = params?.search?.trim() || null;
    const estado = params?.estado?.trim() || 'TODOS';
    const ordenarPor = params?.ordenarPor?.trim() || 'PRODUCTO_ASC';

    const rows = await this.prisma.$queryRawUnsafe<any[]>(
      'CALL sp_listar_existencias_almacen(?, ?, ?, ?, ?, ?, ?)',
      negocioId,
      almacenId,
      search,
      estado,
      ordenarPor,
      limit,
      offset,
    );

    const items = Array.isArray(rows) ? rows : [];
    const totalRegistros = items.length > 0 ? Number(items[0].f23 ?? items[0].total_registros ?? items.length) : 0;
    const totalPaginas = Math.max(1, Math.ceil(totalRegistros / limit));

    return {
      data: items.map((r) => {
        const filaNro = Number(r.f0 ?? r.fila_nro ?? 1);
        const stockId = r.f1 ?? r.stock_id;
        const almacenId = r.f2 ?? r.almacen_id;
        const almacenNombre = r.f3 ?? r.almacen_nombre;
        const almacenTipo = r.f4 ?? r.almacen_tipo;
        const productoId = r.f5 ?? r.producto_id;
        const productoNombre = r.f6 ?? r.producto_nombre;
        const productoSku = r.f7 ?? r.producto_sku;
        const productoCodigoBarras = r.f8 ?? r.producto_codigo_barras;
        const categoriaNombre = r.f9 ?? r.categoria_nombre;
        const unidadMedidaSimbolo = r.f10 ?? r.unidad_medida_simbolo;
        const costoPromedio = Number(r.f11 ?? r.costo_promedio ?? 0);
        const precioVenta = Number(r.f12 ?? r.precio_venta ?? 0);
        const codigoExistencia = r.f13 ?? r.codigo_existencia;
        const cantidadActual = Number(r.f14 ?? r.cantidad_actual ?? 0);
        const cantidadReservada = Number(r.f15 ?? r.cantidad_reservada ?? 0);
        const cantidadDisponible = Number(r.f16 ?? r.cantidad_disponible ?? 0);
        const loteId = r.f17 ?? r.lote_id;
        const codigoLote = r.f18 ?? r.codigo_lote;
        const rawFabricacion = r.f19 ?? r.fecha_fabricacion;
        const rawVencimiento = r.f20 ?? r.fecha_vencimiento;
        const diasRestantes =
          r.f21 !== null && r.f21 !== undefined
            ? Number(r.f21)
            : r.dias_restantes !== null && r.dias_restantes !== undefined
              ? Number(r.dias_restantes)
              : null;
        const estadoExistencia = r.f22 ?? r.estado_existencia ?? 'DISPONIBLE';

        return {
          filaNro,
          stockId,
          almacenId,
          almacenNombre,
          almacenTipo,
          productoId,
          productoNombre,
          productoSku,
          productoCodigoBarras,
          categoriaNombre,
          unidadMedidaSimbolo,
          costoPromedio,
          precioVenta,
          codigoExistencia,
          cantidadActual,
          cantidadReservada,
          cantidadDisponible,
          loteId,
          codigoLote,
          fechaFabricacion: rawFabricacion ? String(rawFabricacion).split('T')[0] : null,
          fechaVencimiento: rawVencimiento ? String(rawVencimiento).split('T')[0] : null,
          diasRestantes,
          estadoExistencia,
        };
      }),
      paginacion: {
        totalRegistros,
        totalPaginas,
        paginaActual: page,
        limite: limit,
        tieneMas: page < totalPaginas,
      },
    };
  }

  async create(tenant: TenantContext, dto: CreateAlmacenDto) {
    const sucursal = await this.prisma.sucursal.findFirst({
      where: {
        id: dto.sucursalId,
        negocio_id: tenant.negocioId,
        deleted_at: null,
      },
    });

    if (!sucursal) {
      throw new NotFoundException('La sucursal especificada no pertenece a este negocio');
    }

    if (tenant.config && tenant.config.usa_multi_almacen === false) {
      const existingCount = await this.prisma.almacen.count({
        where: {
          deleted_at: null,
          sucursal: {
            negocio_id: tenant.negocioId,
            deleted_at: null,
          },
        },
      });
      if (existingCount >= 1) {
        throw new BadRequestException(
          'El negocio tiene deshabilitado el modo multi-almacén en su configuración',
        );
      }
    }

    return this.prisma.almacen.create({
      data: {
        sucursal_id: dto.sucursalId,
        nombre: dto.nombre.trim(),
        tipo: dto.tipo,
        descripcion: dto.descripcion?.trim() ?? null,
      },
    });
  }

  async update(negocioId: string, id: string, dto: UpdateAlmacenDto) {
    await this.findOne(negocioId, id);

    return this.prisma.almacen.update({
      where: { id },
      data: {
        ...(dto.nombre !== undefined ? { nombre: dto.nombre.trim() } : {}),
        ...(dto.tipo !== undefined ? { tipo: dto.tipo } : {}),
        ...(dto.descripcion !== undefined ? { descripcion: dto.descripcion.trim() } : {}),
        ...(dto.activo !== undefined ? { activo: dto.activo } : {}),
      },
    });
  }

  async softDelete(negocioId: string, id: string) {
    await this.findOne(negocioId, id);

    const stockSum = await this.prisma.stock_almacen.aggregate({
      where: { almacen_id: id },
      _sum: { cantidad_actual: true },
    });
    const currentStock = stockSum._sum.cantidad_actual ?? 0;
    if (currentStock > 0) {
      throw new BadRequestException(
        `No se puede eliminar el almacén porque aún tiene ${currentStock} unidades físicas en existencia`,
      );
    }

    const totalActive = await this.prisma.almacen.count({
      where: {
        deleted_at: null,
        sucursal: {
          negocio_id: negocioId,
          deleted_at: null,
        },
      },
    });
    if (totalActive <= 1) {
      throw new BadRequestException('El negocio debe conservar al menos un almacén activo');
    }

    return this.prisma.almacen.update({
      where: { id },
      data: {
        activo: false,
        deleted_at: new Date(),
      },
      select: {
        id: true,
        nombre: true,
        deleted_at: true,
      },
    });
  }
}

