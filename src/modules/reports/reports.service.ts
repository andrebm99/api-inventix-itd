import { BadRequestException, Injectable, NotFoundException } from '@nestjs/common';
import {
  almacen_tipo,
  movimiento_estado,
  movimiento_tipo,
  producto_lote_estado,
  recomendacion_reposicion_ia_estado,
  venta_estado,
} from '@prisma/client';
import { PrismaService } from '../../core/database/prisma.service.js';
import type {
  KardexFilterDto,
  MermasReportFilterDto,
  VentasReportFilterDto,
} from './dto/reports.dto.js';
import type { TenantContext } from '../../core/types/auth.types.js';

@Injectable()
export class ReportsService {
  constructor(private readonly prisma: PrismaService) {}

  // ==================== DASHBOARD RESUMEN ====================

  async getDashboardSummary(negocioId: string) {
    const todayStart = new Date();
    todayStart.setHours(0, 0, 0, 0);

    const thirtyDaysAgo = new Date();
    thirtyDaysAgo.setDate(thirtyDaysAgo.getDate() - 30);

    const [
      totalProductosActivos,
      stocks,
      ventasHoyAgg,
      lotesPorVencer,
      lotesVencidos,
      recomPendientes,
    ] = await Promise.all([
      this.prisma.producto.count({
        where: { negocio_id: negocioId, deleted_at: null, activo: true },
      }),
      this.prisma.stock_almacen.findMany({
        where: {
          almacen: {
            deleted_at: null,
            sucursal: { negocio_id: negocioId, deleted_at: null },
          },
          producto: {
            deleted_at: null,
            activo: true,
          },
        },
        select: {
          producto_id: true,
          cantidad_actual: true,
          cantidad_reservada: true,
          producto: { select: { costo_promedio: true } },
        },
      }),
      this.prisma.venta.aggregate({
        where: {
          negocio_id: negocioId,
          estado: venta_estado.EMITIDA,
          fecha_venta: { gte: todayStart },
        },
        _sum: { total: true },
        _count: { id: true },
      }),
      this.prisma.producto_lote.count({
        where: {
          producto: { negocio_id: negocioId, deleted_at: null },
          estado: producto_lote_estado.POR_VENCER,
        },
      }),
      this.prisma.producto_lote.count({
        where: {
          producto: { negocio_id: negocioId, deleted_at: null },
          estado: producto_lote_estado.VENCIDO,
        },
      }),
      this.prisma.recomendacion_reposicion_ia.count({
        where: {
          negocio_id: negocioId,
          estado: recomendacion_reposicion_ia_estado.PENDIENTE,
        },
      }),
    ]);

    let totalUnidadesFisicas = 0;
    let valorTotalInventario = 0;
    const stockByProduct = new Map<string, number>();

    for (const s of stocks) {
      totalUnidadesFisicas += s.cantidad_actual;
      const unitCost = Number(s.producto.costo_promedio ?? 0);
      valorTotalInventario += Math.max(0, s.cantidad_actual) * unitCost;

      const current = stockByProduct.get(s.producto_id) ?? 0;
      stockByProduct.set(s.producto_id, current + s.cantidad_actual);
    }

    const policies = await this.prisma.politica_reposicion.findMany({
      where: {
        producto: { negocio_id: negocioId, deleted_at: null, activo: true },
      },
      select: { producto_id: true, punto_reorden: true },
    });
    const ropByProduct = new Map<string, number>();
    for (const p of policies) {
      ropByProduct.set(p.producto_id, p.punto_reorden ?? 0);
    }

    let productosSinStock = 0;
    let productosStockBajo = 0;

    const allActiveProductIds = await this.prisma.producto.findMany({
      where: { negocio_id: negocioId, deleted_at: null, activo: true },
      select: { id: true },
    });

    for (const p of allActiveProductIds) {
      const stock = stockByProduct.get(p.id) ?? 0;
      const rop = ropByProduct.get(p.id) ?? 0;

      if (stock <= 0) {
        productosSinStock += 1;
      } else if (stock <= rop) {
        productosStockBajo += 1;
      }
    }

    // Top 5 productos vendidos en los últimos 30 días
    const topSalesLines = await this.prisma.detalle_venta.findMany({
      where: {
        venta: {
          negocio_id: negocioId,
          estado: venta_estado.EMITIDA,
          fecha_venta: { gte: thirtyDaysAgo },
        },
      },
      select: {
        producto_id: true,
        cantidad: true,
        subtotal_linea: true,
        producto: { select: { nombre: true, sku: true } },
      },
    });

    const topMap = new Map<
      string,
      { nombre: string; sku: string | null; unidadesVendidas: number; montoTotal: number }
    >();

    for (const line of topSalesLines) {
      const prev = topMap.get(line.producto_id) ?? {
        nombre: line.producto.nombre,
        sku: line.producto.sku,
        unidadesVendidas: 0,
        montoTotal: 0,
      };
      prev.unidadesVendidas += line.cantidad;
      prev.montoTotal += Number(line.subtotal_linea);
      topMap.set(line.producto_id, prev);
    }

    const topProductos = [...topMap.entries()]
      .map(([productoId, data]) => ({
        productoId,
        nombre: data.nombre,
        sku: data.sku,
        unidadesVendidas: data.unidadesVendidas,
        montoTotal: Number(data.montoTotal.toFixed(2)),
      }))
      .sort((a, b) => b.unidadesVendidas - a.unidadesVendidas)
      .slice(0, 5);

    return {
      inventario: {
        totalProductosActivos,
        totalUnidadesFisicas,
        valorTotalInventario: Number(valorTotalInventario.toFixed(2)),
      },
      ventasHoy: {
        totalVendido: Number((ventasHoyAgg._sum.total ?? 0).toFixed(2)),
        cantidadComprobantes: ventasHoyAgg._count.id,
      },
      alertas: {
        productosSinStock,
        productosStockBajo,
        lotesPorVencer,
        lotesVencidos,
        recomendacionesPendientes: recomPendientes,
      },
      topProductosMasVendidos: topProductos,
    };
  }

  private extractErrorMessage(error: any): string {
    const raw = error?.message || String(error);
    const match = raw.match(/MESSAGE_TEXT\s*=\s*'([^']+)'/i)
      || raw.match(/1644[^\n:]*:\s*([^\n\r]+)/i);
    return match ? match[1].trim() : (error?.message || 'Error en la base de datos');
  }

  // ==================== KÁRDEX CRONOLÓGICO VALORIZADO ====================

  async getChronologicalKardex(
    negocioId: string,
    productoId: string,
    filter?: KardexFilterDto,
  ) {
    const producto = await this.prisma.producto.findFirst({
      where: { id: productoId, negocio_id: negocioId, deleted_at: null },
      select: { id: true, nombre: true, sku: true, costo_promedio: true, precio_venta_base: true },
    });

    if (!producto) {
      throw new NotFoundException('Producto no encontrado en este negocio');
    }

    try {
      const rawRows: any[] = await this.prisma.$queryRawUnsafe(
        `CALL sp_consultar_kardex_valorizado(?, ?, ?, ?, ?)`,
        negocioId,
        productoId,
        filter?.almacenId || null,
        filter?.fechaInicio ? new Date(filter.fechaInicio) : null,
        filter?.fechaFin ? new Date(filter.fechaFin) : null,
      );

      let totalEntradasCantidad = 0;
      let totalEntradasValor = 0;
      let totalSalidasCantidad = 0;
      let totalSalidasValor = 0;
      let saldoInicialCantidad = 0;
      let saldoInicialValor = 0;
      let saldoFinalCantidad = 0;
      let saldoFinalValor = 0;
      let costoPromedioFinal = Number(producto.costo_promedio ?? 0);

      const lineasKardex = (rawRows || []).map((row: any) => {
        const filaNro = Number(row.f0 ?? row.fila_nro ?? 0);
        const movimientoId = row.f1 ?? row.movimiento_id ?? null;
        const fecha = row.f2 ?? row.fecha;
        const tipo = row.f3 ?? row.tipo;
        const motivo = row.f4 ?? row.concepto;
        const codigoTransferencia = row.f5 ?? row.codigo_transferencia ?? null;
        const sucursal = row.f6 ?? row.sucursal ?? null;
        const almacenOrigen = row.f7 ?? row.almacen_origen ?? null;
        const almacenDestino = row.f8 ?? row.almacen_destino ?? null;
        const proveedor = row.f9 ?? row.proveedor ?? null;
        const lote = row.f10 ?? row.lote ?? null;
        const loteVencimiento = row.f11 ?? row.lote_vencimiento ?? null;
        const entCant = Number(row.f12 ?? row.entrada_cantidad ?? 0);
        const entCosto = Number(row.f13 ?? row.entrada_costo_unitario ?? 0);
        const entTotal = Number(row.f14 ?? row.entrada_total ?? 0);
        const salCant = Number(row.f15 ?? row.salida_cantidad ?? 0);
        const salCosto = Number(row.f16 ?? row.salida_costo_unitario ?? 0);
        const salTotal = Number(row.f17 ?? row.salida_total ?? 0);
        const sldCant = Number(row.f18 ?? row.saldo_cantidad ?? 0);
        const sldCosto = Number(row.f19 ?? row.saldo_costo_promedio ?? 0);
        const sldTotal = Number(row.f20 ?? row.saldo_total ?? 0);
        const esSaldoInicial = Boolean(row.f21 ?? row.es_saldo_inicial ?? (filaNro === 0));

        if (esSaldoInicial) {
          saldoInicialCantidad = sldCant;
          saldoInicialValor = sldTotal;
        } else {
          totalEntradasCantidad += entCant;
          totalEntradasValor += entTotal;
          totalSalidasCantidad += salCant;
          totalSalidasValor += salTotal;
        }

        saldoFinalCantidad = sldCant;
        saldoFinalValor = sldTotal;
        costoPromedioFinal = sldCosto;

        return {
          filaNro,
          movimientoId,
          fecha,
          tipo,
          motivo,
          codigoTransferencia,
          sucursal,
          almacenOrigen,
          almacenDestino,
          proveedor,
          lote,
          loteVencimiento,
          entrada: {
            cantidad: entCant,
            costoUnitario: Number(entCosto.toFixed(4)),
            total: Number(entTotal.toFixed(2)),
          },
          salida: {
            cantidad: salCant,
            costoUnitario: Number(salCosto.toFixed(4)),
            total: Number(salTotal.toFixed(2)),
          },
          saldo: {
            cantidad: sldCant,
            costoPromedio: Number(sldCosto.toFixed(4)),
            valorTotal: Number(sldTotal.toFixed(2)),
          },
          esSaldoInicial,
        };
      });

      let lineasFiltradas = lineasKardex;

      // Filtrado opcional en memoria sobre los resultados del kárdex
      if (filter?.lote?.trim()) {
        const loteFilter = filter.lote.trim().toLowerCase();
        lineasFiltradas = lineasFiltradas.filter(
          (l) => l.esSaldoInicial || (l.lote && l.lote.toLowerCase().includes(loteFilter)),
        );
      }

      if (filter?.search?.trim()) {
        const s = filter.search.trim().toLowerCase();
        lineasFiltradas = lineasFiltradas.filter(
          (l) =>
            l.esSaldoInicial ||
            (l.motivo && l.motivo.toLowerCase().includes(s)) ||
            (l.tipo && l.tipo.toLowerCase().includes(s)) ||
            (l.codigoTransferencia && l.codigoTransferencia.toLowerCase().includes(s)) ||
            (l.lote && l.lote.toLowerCase().includes(s)) ||
            (l.almacenOrigen && l.almacenOrigen.toLowerCase().includes(s)) ||
            (l.almacenDestino && l.almacenDestino.toLowerCase().includes(s)) ||
            (l.proveedor && l.proveedor.toLowerCase().includes(s)),
        );
      }

      const totalRegistros = lineasFiltradas.length;
      const page = Math.max(1, Number(filter?.page) || 1);
      const limit = Math.max(1, Math.min(500, Number(filter?.limit) || 10));
      const totalPaginas = Math.ceil(totalRegistros / limit) || 1;
      const offset = (page - 1) * limit;

      const lineasPaginadas = lineasFiltradas.slice(offset, offset + limit);

      return {
        producto: {
          id: producto.id,
          nombre: producto.nombre,
          sku: producto.sku,
          costoPromedioActual: Number(producto.costo_promedio ?? 0),
          precioVentaBase: Number(producto.precio_venta_base),
        },
        filtroAplicado: filter ?? {},
        resumen: {
          saldoInicial: {
            cantidad: saldoInicialCantidad,
            valorTotal: Number(saldoInicialValor.toFixed(2)),
          },
          totalEntradas: {
            cantidad: totalEntradasCantidad,
            valorTotal: Number(totalEntradasValor.toFixed(2)),
          },
          totalSalidas: {
            cantidad: totalSalidasCantidad,
            valorTotal: Number(totalSalidasValor.toFixed(2)),
          },
          saldoFinal: {
            cantidad: saldoFinalCantidad,
            costoPromedio: Number(costoPromedioFinal.toFixed(4)),
            valorTotal: Number(saldoFinalValor.toFixed(2)),
          },
        },
        totalMovimientos: lineasKardex.filter((l) => !l.esSaldoInicial).length,
        lineasKardex: lineasPaginadas,
        todasLasLineas: lineasKardex, // Para exportación CSV completa sin truncamiento
        paginacion: {
          totalRegistros,
          totalPaginas,
          paginaActual: page,
          limite: limit,
          tieneMas: page < totalPaginas,
        },
      };
    } catch (error: any) {
      throw new BadRequestException(this.extractErrorMessage(error));
    }
  }

  // ==================== REPORTE DE VENTAS ====================

  async getSalesReport(negocioId: string, filter?: VentasReportFilterDto) {
    const startDate = filter?.fechaInicio ? new Date(filter.fechaInicio) : undefined;
    const endDate = filter?.fechaFin ? new Date(`${filter.fechaFin}T23:59:59.999Z`) : undefined;

    const ventas = await this.prisma.venta.findMany({
      where: {
        negocio_id: negocioId,
        estado: venta_estado.EMITIDA,
        ...(filter?.sucursalId ? { sucursal_id: filter.sucursalId } : {}),
        ...(startDate || endDate
          ? {
              fecha_venta: {
                ...(startDate ? { gte: startDate } : {}),
                ...(endDate ? { lte: endDate } : {}),
              },
            }
          : {}),
      },
      include: {
        sucursal: { select: { id: true, nombre: true } },
        almacen: { select: { id: true, nombre: true } },
        pago_venta: {
          include: { metodo_pago: { select: { id: true, nombre: true } } },
        },
      },
      orderBy: { fecha_venta: 'desc' },
    });

    let totalSubtotal = 0;
    let totalImpuesto = 0;
    let totalDescuento = 0;
    let totalFacturado = 0;
    const pagosPorMetodo = new Map<string, { metodo: string; monto: number; cantidad: number }>();

    for (const v of ventas) {
      totalSubtotal += Number(v.subtotal);
      totalImpuesto += Number(v.impuesto);
      totalDescuento += Number(v.descuento_global ?? 0);
      totalFacturado += Number(v.total);

      for (const p of v.pago_venta) {
        const metodoNombre = p.metodo_pago.nombre;
        const prev = pagosPorMetodo.get(metodoNombre) ?? {
          metodo: metodoNombre,
          monto: 0,
          cantidad: 0,
        };
        prev.monto += Number(p.monto);
        prev.cantidad += 1;
        pagosPorMetodo.set(metodoNombre, prev);
      }
    }

    return {
      totales: {
        cantidadVentas: ventas.length,
        subtotal: Number(totalSubtotal.toFixed(2)),
        impuesto: Number(totalImpuesto.toFixed(2)),
        descuento: Number(totalDescuento.toFixed(2)),
        totalFacturado: Number(totalFacturado.toFixed(2)),
      },
      desglosePorMetodoPago: [...pagosPorMetodo.values()].map((p) => ({
        ...p,
        monto: Number(p.monto.toFixed(2)),
      })),
      ventas: ventas.map((v) => ({
        id: v.id,
        numeroComprobante: v.numero_comprobante,
        fecha: v.fecha_venta,
        sucursal: v.sucursal.nombre,
        almacen: v.almacen.nombre,
        total: Number(v.total),
      })),
    };
  }

  // ==================== REPORTE DE MERMAS Y CUARENTENA ====================

  async getWasteReport(negocioId: string, filter?: MermasReportFilterDto) {
    const startDate = filter?.fechaInicio ? new Date(filter.fechaInicio) : undefined;
    const endDate = filter?.fechaFin ? new Date(`${filter.fechaFin}T23:59:59.999Z`) : undefined;

    const mermas = await this.prisma.movimiento.findMany({
      where: {
        negocio_id: negocioId,
        estado: movimiento_estado.COMPLETADO,
        OR: [
          { tipo: movimiento_tipo.SALIDA_MERMA },
          { almacen_movimiento_almacen_destino_idToalmacen: { tipo: almacen_tipo.MERMAS_CUARENTENA } },
        ],
        ...(filter?.sucursalId ? { sucursal_id: filter.sucursalId } : {}),
        ...(startDate || endDate
          ? {
              fecha_aplicacion: {
                ...(startDate ? { gte: startDate } : {}),
                ...(endDate ? { lte: endDate } : {}),
              },
            }
          : {}),
      },
      include: {
        sucursal: { select: { id: true, nombre: true } },
        almacen_movimiento_almacen_origen_idToalmacen: { select: { id: true, nombre: true, tipo: true } },
        almacen_movimiento_almacen_destino_idToalmacen: { select: { id: true, nombre: true, tipo: true } },
        usuario: { select: { id: true, nombre: true } },
        detalle_movimiento: {
          include: {
            producto: { select: { id: true, nombre: true, sku: true, costo_promedio: true } },
            producto_lote: { select: { id: true, codigo_lote: true, fecha_vencimiento: true } },
          },
        },
      },
      orderBy: { fecha_aplicacion: 'desc' },
    });

    let totalUnidadesMermadas = 0;
    let valorTotalPerdida = 0;

    const detalle = [];
    for (const mov of mermas) {
      for (const line of mov.detalle_movimiento) {
        const costoUnit = Number(line.costo_unitario || line.producto.costo_promedio || 0);
        const valorPerdida = line.cantidad * costoUnit;

        totalUnidadesMermadas += line.cantidad;
        valorTotalPerdida += valorPerdida;

        detalle.push({
          movimientoId: mov.id,
          fecha: mov.fecha_aplicacion ?? mov.fecha_registro,
          tipo: mov.tipo,
          motivo: mov.motivo,
          sucursal: mov.sucursal.nombre,
          almacenOrigen: mov.almacen_movimiento_almacen_origen_idToalmacen?.nombre ?? null,
          almacenDestino: mov.almacen_movimiento_almacen_destino_idToalmacen?.nombre ?? null,
          responsable: mov.usuario.nombre,
          producto: {
            id: line.producto.id,
            nombre: line.producto.nombre,
            sku: line.producto.sku,
          },
          lote: line.producto_lote?.codigo_lote ?? null,
          fechaVencimientoLote: line.producto_lote?.fecha_vencimiento ?? null,
          cantidad: line.cantidad,
          costoUnitario: Number(costoUnit.toFixed(4)),
          valorPerdida: Number(valorPerdida.toFixed(2)),
        });
      }
    }

    return {
      resumen: {
        totalMovimientos: mermas.length,
        totalUnidadesMermadas,
        valorTotalPerdida: Number(valorTotalPerdida.toFixed(2)),
      },
      detalle,
    };
  }

  // ==================== CIERRE FORMAL DE INVENTARIO ====================

  async ejecutarCierreInventario(
    tenant: TenantContext,
    body?: {
      almacenId?: string;
      fechaCierre?: string;
      tipoPeriodo?: string;
      observaciones?: string;
      sobrescribir?: boolean;
    },
  ) {
    const fechaCierre = body?.fechaCierre ? body.fechaCierre : null;
    const tipoPeriodo = body?.tipoPeriodo || 'DIARIO';
    const observaciones = body?.observaciones || 'Cierre diario ejecutado desde panel';
    const sobrescribir = body?.sobrescribir ?? true; // Por defecto permitir actualizar en invocación manual

    try {
      await this.prisma.$executeRawUnsafe(
        `SET @alms = 0; SET @uds = 0; SET @valor = 0.0;`,
      );

      await this.prisma.$queryRawUnsafe(
        `CALL sp_ejecutar_cierre_inventario(?, ?, ?, ?, ?, ?, ?, @alms, @uds, @valor);`,
        tenant.negocioId,
        tenant.usuarioId,
        body?.almacenId || null,
        fechaCierre,
        tipoPeriodo,
        observaciones,
        sobrescribir ? 1 : 0,
      );

      // Consultar los almacenes cerrados para retornar resultados
      const cierresCreados = await this.prisma.cierre_inventario_periodo.findMany({
        where: {
          negocio_id: tenant.negocioId,
          ...(fechaCierre ? { fecha_cierre: new Date(fechaCierre) } : {}),
          tipo_periodo: tipoPeriodo as any,
          ...(body?.almacenId ? { almacen_id: body.almacenId } : {}),
        },
        include: {
          almacen: { select: { id: true, nombre: true } },
          sucursal: { select: { id: true, nombre: true } },
        },
        orderBy: { created_at: 'desc' },
      });

      return {
        mensaje: 'Cierre de inventario ejecutado exitosamente',
        almacenesProcesados: cierresCreados.length,
        resultados: cierresCreados.map((c) => ({
          cierreId: c.id,
          almacenId: c.almacen_id,
          almacenNombre: c.almacen.nombre,
          sucursalNombre: c.sucursal.nombre,
          fechaCierre: c.fecha_cierre,
          tipoPeriodo: c.tipo_periodo,
          totalUnidades: c.total_unidades_cerradas,
          valorTotal: Number(c.valor_total_inventario),
        })),
      };
    } catch (error: any) {
      throw new BadRequestException(this.extractErrorMessage(error));
    }
  }
}

