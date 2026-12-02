import {
  BadRequestException,
  Inject,
  Injectable,
  Logger,
  NotFoundException,
} from '@nestjs/common';
import { Cron } from '@nestjs/schedule';
import {
  almacen_tipo,
  clasificacion_abc_clase,
  movimiento_tipo,
  recomendacion_reposicion_ia_estado,
  venta_estado,
} from '@prisma/client';
import { PrismaService } from '../../core/database/prisma.service.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import { InventoryService } from '../inventory/inventory.service.js';
import {
  EXPLANATION_GENERATOR_PORT,
  type ExplanationGeneratorPort,
} from './domain/explanation.port.js';
import {
  type DecideRecommendationDto,
  DecisionRecomendacion,
  type ListAbcQueryDto,
  type ListPoliticasQueryDto,
  type RunForecastDto,
} from './dto/ai-assistant.dto.js';

@Injectable()
export class AiAssistantService {
  private readonly logger = new Logger(AiAssistantService.name);

  constructor(
    private readonly prisma: PrismaService,
    private readonly inventoryService: InventoryService,
    @Inject(EXPLANATION_GENERATOR_PORT)
    private readonly explanationGenerator: ExplanationGeneratorPort,
  ) {}

  /**
   * Ejecución automática diaria a las 00:15 tras el cierre de las 23:59.
   */
  @Cron('15 0 * * *')
  async handleDailyForecastJob(): Promise<void> {
    this.logger.log('Ejecutando análisis predictivo diario de reposición IA');
    const businesses = await this.prisma.negocio.findMany({
      where: { deleted_at: null, activo: true },
      select: { id: true },
    });

    for (const business of businesses) {
      try {
        await this.runAnalysisForBusiness(business.id, {
          ventanaDias: 30,
          diasCoberturaObjetivo: 14,
        });
      } catch (error) {
        this.logger.error(
          `Error en análisis predictivo para negocio ${business.id}`,
          error instanceof Error ? error.stack : String(error),
        );
      }
    }
  }

  async runAnalysis(tenant: TenantContext, dto: RunForecastDto) {
    return this.runAnalysisForBusiness(tenant.negocioId, dto);
  }

  getProviderStatus() {
    return this.explanationGenerator.getStatus();
  }

  testProviderConnection() {
    return this.explanationGenerator.testConnection();
  }

  async listRecommendations(
    negocioId: string,
    filters?: {
      estado?: recomendacion_reposicion_ia_estado;
      sucursalId?: string;
    },
  ) {
    return this.prisma.recomendacion_reposicion_ia.findMany({
      where: {
        negocio_id: negocioId,
        ...(filters?.estado ? { estado: filters.estado } : {}),
        ...(filters?.sucursalId ? { sucursal_id: filters.sucursalId } : {}),
      },
      include: {
        sucursal: { select: { id: true, nombre: true } },
        producto: {
          select: {
            id: true,
            nombre: true,
            sku: true,
            costo_promedio: true,
            precio_venta_base: true,
            maneja_lotes: true,
          },
        },
        proveedor: {
          select: {
            id: true,
            razon_social: true,
            ruc: true,
            lead_time_promedio_dias: true,
          },
        },
      },
      orderBy: [{ estado: 'asc' }, { fecha_generacion: 'desc' }],
    });
  }

  async listForecasts(
    negocioId: string,
    filters?: import('./dto/ai-assistant.dto.js').ListPronosticosQueryDto,
  ) {
    const page = Math.max(1, Number(filters?.page) || 1);
    const limit = Math.max(1, Math.min(500, Number(filters?.limit) || 10));
    const offset = (page - 1) * limit;

    const horizonteDias = Number(filters?.horizonteDias) || 30;
    const ventanaHistoricaDias = Number(filters?.ventanaHistoricaDias) || 60;

    const rows = await this.prisma.$queryRawUnsafe<any[]>(
      'CALL sp_consultar_pronostico_demanda(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      negocioId,
      filters?.productoId || null,
      horizonteDias,
      ventanaHistoricaDias,
      filters?.categoriaId || null,
      filters?.riesgoQuiebre || 'TODOS',
      filters?.search?.trim() || null,
      filters?.ordenarPor || 'QUIEBRE_ASC',
      limit,
      offset,
    );

    const totalRegistros =
      rows.length > 0 ? Number(rows[0].f34 ?? rows[0].total_registros ?? 0) : 0;
    const totalPaginas = Math.ceil(totalRegistros / limit) || 1;

    const metricas = {
      totalEnRiesgoQuiebre:
        rows.length > 0
          ? Number(rows[0].f35 ?? rows[0].total_en_riesgo_quiebre ?? 0)
          : 0,
      totalDeficitUnidades:
        rows.length > 0
          ? Number(rows[0].f36 ?? rows[0].total_deficit_unidades_global ?? 0)
          : 0,
      totalInversionRequerida:
        rows.length > 0
          ? Number(rows[0].f37 ?? rows[0].total_inversion_requerida_global ?? 0)
          : 0,
      horizonteDias,
      ventanaHistoricaDias,
    };

    const data = rows.map((r) => {
      const filaNro = Number(r.f0 ?? r.fila_nro ?? 1);
      const productoId = r.f1 ?? r.producto_id;
      const productoNombre = r.f2 ?? r.producto_nombre;
      const productoSku = r.f3 ?? r.producto_sku;
      const productoCodigoBarras = r.f4 ?? r.producto_codigo_barras;
      const categoriaId = r.f5 ?? r.categoria_id;
      const categoriaNombre = r.f6 ?? r.categoria_nombre;
      const unidadMedidaSimbolo = r.f7 ?? r.unidad_medida_simbolo;
      const costoPromedio = Number(r.f8 ?? r.costo_promedio ?? 0);
      const precioVenta = Number(r.f9 ?? r.precio_venta ?? 0);
      const stockTotal = Number(r.f10 ?? r.stock_total ?? 0);
      const stockDisponible = Number(r.f11 ?? r.stock_disponible ?? 0);
      const unidadesVendidasHistoricas = Number(
        r.f12 ?? r.unidades_vendidas_historicas ?? 0,
      );
      const diasConVentas = Number(r.f13 ?? r.dias_con_ventas ?? 0);
      const horizonte = Number(r.f14 ?? r.horizonte_dias ?? horizonteDias);
      const ventana = Number(
        r.f15 ?? r.ventana_historica_dias ?? ventanaHistoricaDias,
      );
      const demandaDiariaPromedio = Number(
        r.f16 ?? r.demanda_diaria_promedio ?? 0,
      );
      const demandaProyectada = Number(r.f17 ?? r.demanda_proyectada ?? 0);
      const diasCobertura = Number(r.f18 ?? r.dias_cobertura ?? 999);
      const fechaEstimadaQuiebre = r.f19 ?? r.fecha_estimada_quiebre ?? null;
      const estadoPronostico = r.f20 ?? r.estado_pronostico ?? 'CUBIERTO';
      const deficitProyectado = Number(r.f21 ?? r.deficit_proyectado ?? 0);
      const inversionRequeridaEstimada = Number(
        r.f22 ?? r.inversion_requerida_estimada ?? 0,
      );
      const nivelConfianza = r.f23 ?? r.nivel_confianza ?? 'BAJA';
      const proveedorSugeridoId = r.f24 ?? r.proveedor_sugerido_id ?? null;
      const proveedorSugeridoNombre =
        r.f25 ?? r.proveedor_sugerido_nombre ?? null;
      const proveedorLeadTimeDias =
        r.f26 != null ? Number(r.f26 ?? r.proveedor_lead_time_dias) : null;
      const proveedorCostoCompra =
        r.f27 != null ? Number(r.f27 ?? r.proveedor_costo_compra) : null;
      const recomendacionId = r.f28 ?? r.recomendacion_id ?? null;
      const recomendacionEstado = r.f29 ?? r.recomendacion_estado ?? null;
      const recomendacionCantidadSugerida =
        r.f30 != null
          ? Number(r.f30 ?? r.recomendacion_cantidad_sugerida)
          : null;
      const recomendacionConfianza =
        r.f31 != null ? Number(r.f31 ?? r.recomendacion_confianza) : null;
      const recomendacionMotivo = r.f32 ?? r.recomendacion_motivo ?? null;

      let serieHistorica: Array<{
        semanaAtras: number;
        etiqueta: string;
        unidades: number;
      }> = [];
      const rawSerie = r.f33 ?? r.serie_historica_json;
      if (rawSerie) {
        try {
          const parsed =
            typeof rawSerie === 'string' ? JSON.parse(rawSerie) : rawSerie;
          if (Array.isArray(parsed)) {
            serieHistorica = parsed.map((item: any) => ({
              semanaAtras: Number(item.semana_atras ?? item.semanaAtras ?? 0),
              etiqueta: String(item.etiqueta ?? `Semana -${item.semana_atras}`),
              unidades: Number(item.unidades ?? 0),
            }));
          }
        } catch (e) {
          this.logger.warn(
            `Error al parsear serie_historica_json para producto ${productoId}: ${e}`,
          );
        }
      }

      return {
        filaNro,
        productoId,
        productoNombre,
        productoSku,
        productoCodigoBarras,
        categoriaId,
        categoriaNombre,
        unidadMedidaSimbolo,
        costoPromedio,
        precioVenta,
        stockTotal,
        stockDisponible,
        unidadesVendidasHistoricas,
        diasConVentas,
        horizonteDias: horizonte,
        ventanaHistoricaDias: ventana,
        demandaDiariaPromedio,
        demandaProyectada,
        diasCobertura,
        fechaEstimadaQuiebre,
        estadoPronostico,
        deficitProyectado,
        inversionRequeridaEstimada,
        nivelConfianza,
        proveedorSugeridoId,
        proveedorSugeridoNombre,
        proveedorLeadTimeDias,
        proveedorCostoCompra,
        recomendacionId,
        recomendacionEstado,
        recomendacionCantidadSugerida,
        recomendacionConfianza,
        recomendacionMotivo,
        serieHistorica,
      };
    });

    if (filters?.paginate === false) {
      return data;
    }

    return {
      data,
      metricas,
      paginacion: {
        totalRegistros,
        totalPaginas,
        paginaActual: page,
        limite: limit,
        tieneMas: page < totalPaginas,
      },
    };
  }

  async listAbcClassification(negocioId: string, filters?: ListAbcQueryDto) {
    const page = Math.max(1, Number(filters?.page) || 1);
    const limit = Math.max(1, Math.min(500, Number(filters?.limit) || 10));
    const offset = (page - 1) * limit;

    const rows = await this.prisma.$queryRawUnsafe<any[]>(
      'CALL sp_listar_clasificacion_abc(?, ?, ?, ?, ?, ?, ?)',
      negocioId,
      filters?.clase || 'TODOS',
      filters?.categoriaId || null,
      filters?.search?.trim() || null,
      filters?.ordenarPor || 'VALOR_DESC',
      limit,
      offset,
    );

    const totalRegistros =
      rows.length > 0 ? Number(rows[0].f24 ?? rows[0].total_registros ?? 0) : 0;
    const totalPaginas = Math.ceil(totalRegistros / limit) || 1;

    const metricas = {
      granTotalConsumo:
        rows.length > 0
          ? Number(rows[0].f17 ?? rows[0].gran_total_consumo ?? 0)
          : 0,
      totalClaseA:
        rows.length > 0 ? Number(rows[0].f18 ?? rows[0].total_clase_a ?? 0) : 0,
      totalClaseB:
        rows.length > 0 ? Number(rows[0].f19 ?? rows[0].total_clase_b ?? 0) : 0,
      totalClaseC:
        rows.length > 0 ? Number(rows[0].f20 ?? rows[0].total_clase_c ?? 0) : 0,
    };

    const data = rows.map((r) => {
      const id = r.f1 ?? r.id;
      const productoId = r.f2 ?? r.producto_id;
      const productoNombre = r.f3 ?? r.producto_nombre;
      const productoSku = r.f4 ?? r.producto_sku;
      const productoCodigoBarras = r.f5 ?? r.producto_codigo_barras;
      const categoriaId = r.f6 ?? r.categoria_id;
      const categoriaNombre = r.f7 ?? r.categoria_nombre;
      const unidadMedidaSimbolo = r.f8 ?? r.unidad_medida_simbolo;
      const costoPromedio = Number(r.f9 ?? r.costo_promedio ?? 0);
      const precioVenta = Number(r.f10 ?? r.precio_venta ?? 0);
      const stockTotal = Number(r.f11 ?? r.stock_total ?? 0);
      const stockDisponible = Number(r.f12 ?? r.stock_disponible ?? 0);
      const clase = r.f13 ?? r.clase;
      const valorConsumo = Number(r.f14 ?? r.valor_consumo ?? 0);
      const porcentajeParticipacion = Number(
        r.f15 ?? r.porcentaje_participacion ?? 0,
      );
      const porcentajeAcumulado = Number(r.f16 ?? r.porcentaje_acumulado ?? 0);
      const periodoInicio = r.f21 ?? r.periodo_inicio;
      const periodoFin = r.f22 ?? r.periodo_fin;
      const calculadoEl = r.f23 ?? r.calculado_el;

      return {
        filaNro: Number(r.f0 ?? r.fila_nro ?? 1),
        id,
        productoId,
        productoNombre,
        productoSku,
        productoCodigoBarras,
        categoriaId,
        categoriaNombre,
        unidadMedidaSimbolo,
        costoPromedio,
        precioVenta,
        stockTotal,
        stockDisponible,
        clase,
        valorConsumo,
        porcentajeParticipacion,
        porcentajeAcumulado,
        periodoInicio,
        periodoFin,
        calculadoEl,
        producto: {
          id: productoId,
          nombre: productoNombre,
          sku: productoSku,
          precio_venta_base: precioVenta,
        },
        product: {
          id: productoId,
          name: productoNombre,
          sku: productoSku,
        },
        classification: clase,
        consumptionValue: valorConsumo,
        participationPercentage: porcentajeParticipacion,
        periodStart: periodoInicio,
        periodEnd: periodoFin,
        calculatedAt: calculadoEl,
      };
    });

    if (filters?.paginate === false) {
      return data;
    }

    return {
      data,
      metricas,
      paginacion: {
        totalRegistros,
        totalPaginas,
        paginaActual: page,
        limite: limit,
        tieneMas: page < totalPaginas,
      },
    };
  }

  async listPolicies(
    negocioId: string,
    filters?: ListPoliticasQueryDto | string,
  ) {
    const options: ListPoliticasQueryDto =
      typeof filters === 'string'
        ? { almacenId: filters, paginate: false }
        : filters || {};

    const page = Math.max(1, Number(options.page) || 1);
    const limit = Math.max(1, Math.min(500, Number(options.limit) || 10));
    const offset = (page - 1) * limit;

    const rows = await this.prisma.$queryRawUnsafe<any[]>(
      'CALL sp_listar_politicas_reposicion(?, ?, ?, ?, ?, ?, ?, ?)',
      negocioId,
      options.almacenId || null,
      options.categoriaId || null,
      options.estado || 'TODOS',
      options.search?.trim() || null,
      options.ordenarPor || 'URGENCIA_DESC',
      limit,
      offset,
    );

    const totalRegistros =
      rows.length > 0 ? Number(rows[0].f29 ?? rows[0].total_registros ?? 0) : 0;
    const totalPaginas = Math.ceil(totalRegistros / limit) || 1;

    const data = rows.map((r) => {
      const id = r.f1 ?? r.id;
      const almacenId = r.f2 ?? r.almacen_id;
      const almacenNombre = r.f3 ?? r.almacen_nombre;
      const sucursalId = r.f4 ?? r.sucursal_id;
      const sucursalNombre = r.f5 ?? r.sucursal_nombre;
      const productoId = r.f6 ?? r.producto_id;
      const productoNombre = r.f7 ?? r.producto_nombre;
      const productoSku = r.f8 ?? r.producto_sku;
      const productoCodigoBarras = r.f9 ?? r.producto_codigo_barras;
      const categoriaId = r.f10 ?? r.categoria_id;
      const categoriaNombre = r.f11 ?? r.categoria_nombre;
      const unidadMedidaSimbolo = r.f12 ?? r.unidad_medida_simbolo;
      const costoPromedio = Number(r.f13 ?? r.costo_promedio ?? 0);
      const precioVenta = Number(r.f14 ?? r.precio_venta ?? 0);
      const stockActual = Number(r.f15 ?? r.stock_actual ?? 0);
      const stockReservado = Number(r.f16 ?? r.stock_reservado ?? 0);
      const stockDisponible = Number(r.f17 ?? r.stock_disponible ?? 0);
      const stockSeguridad = Number(r.f18 ?? r.stock_seguridad ?? 0);
      const puntoReorden = Number(r.f19 ?? r.punto_reorden ?? 0);
      const stockMaximo = Number(r.f20 ?? r.stock_maximo ?? 0);
      const estadoReposicion = r.f21 ?? r.estado_reposicion;
      const cantidadSugerida = Number(r.f22 ?? r.cantidad_sugerida ?? 0);
      const inversionEstimada = Number(r.f23 ?? r.inversion_estimada ?? 0);
      const proveedorSugeridoId = r.f24 ?? r.proveedor_sugerido_id;
      const proveedorSugeridoNombre = r.f25 ?? r.proveedor_sugerido_nombre;
      const proveedorLeadTimeDias =
        r.f26 !== undefined && r.f26 !== null
          ? Number(r.f26)
          : r.proveedor_lead_time_dias !== undefined &&
              r.proveedor_lead_time_dias !== null
            ? Number(r.proveedor_lead_time_dias)
            : null;
      const proveedorCostoCompra =
        r.f27 !== undefined && r.f27 !== null
          ? Number(r.f27)
          : r.proveedor_costo_compra !== undefined &&
              r.proveedor_costo_compra !== null
            ? Number(r.proveedor_costo_compra)
            : null;
      const calculadoEl = r.f28 ?? r.calculado_el;

      return {
        filaNro: Number(r.f0 ?? r.fila_nro ?? 1),
        id,
        almacenId,
        almacenNombre,
        sucursalId,
        sucursalNombre,
        productoId,
        productoNombre,
        productoSku,
        productoCodigoBarras,
        categoriaId,
        categoriaNombre,
        unidadMedidaSimbolo,
        costoPromedio,
        precioVenta,
        stockActual,
        stockReservado,
        stockDisponible,
        stockSeguridad,
        puntoReorden,
        stockMaximo,
        estadoReposicion,
        cantidadSugerida,
        inversionEstimada,
        proveedorSugeridoId,
        proveedorSugeridoNombre,
        proveedorLeadTimeDias,
        proveedorCostoCompra,
        calculadoEl,
        safetyStock: stockSeguridad,
        reorderPoint: puntoReorden,
        maximumStock: stockMaximo,
        calculatedAt: calculadoEl,
        product: {
          id: productoId,
          name: productoNombre,
          sku: productoSku,
        },
        warehouse: {
          id: almacenId,
          name: almacenNombre,
        },
        producto: {
          id: productoId,
          nombre: productoNombre,
          sku: productoSku,
        },
        almacen: {
          id: almacenId,
          nombre: almacenNombre,
        },
      };
    });

    if (options.paginate === false) {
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

  async decideRecommendation(
    tenant: TenantContext,
    id: string,
    dto: DecideRecommendationDto,
  ) {
    const rec = await this.prisma.recomendacion_reposicion_ia.findFirst({
      where: { id, negocio_id: tenant.negocioId },
      include: {
        producto: true,
      },
    });

    if (!rec) {
      throw new NotFoundException('Recomendación de reposición no encontrada');
    }

    if (rec.estado !== recomendacion_reposicion_ia_estado.PENDIENTE) {
      throw new BadRequestException(
        `La recomendación ya fue atendida en estado ${rec.estado}`,
      );
    }

    const nextStatus =
      dto.decision === DecisionRecomendacion.ACEPTADA
        ? recomendacion_reposicion_ia_estado.ACEPTADA
        : recomendacion_reposicion_ia_estado.DESCARTADA;

    return this.prisma.$transaction(async (tx) => {
      const updated = await tx.recomendacion_reposicion_ia.update({
        where: { id },
        data: {
          estado: nextStatus,
          fecha_respuesta: new Date(),
        },
      });

      if (dto.decision === DecisionRecomendacion.DESCARTADA) {
        return {
          recomendacion: updated,
          borradorCompraCreado: null,
          aviso: null,
        };
      }

      if (rec.producto.maneja_lotes) {
        return {
          recomendacion: updated,
          borradorCompraCreado: null,
          aviso:
            'Recomendación aceptada. El producto maneja lotes; registra el lote de ingreso al crear el movimiento ENTRADA_COMPRA.',
        };
      }

      let targetAlmacenId = dto.almacenDestinoId;
      if (targetAlmacenId) {
        const alm = await tx.almacen.findFirst({
          where: {
            id: targetAlmacenId,
            deleted_at: null,
            sucursal: {
              id: rec.sucursal_id,
              negocio_id: tenant.negocioId,
              deleted_at: null,
            },
          },
        });
        if (!alm) {
          throw new NotFoundException(
            'El almacén destino no pertenece a la sucursal de esta recomendación',
          );
        }
      } else {
        const defaultWarehouse = await tx.almacen.findFirst({
          where: {
            sucursal_id: rec.sucursal_id,
            deleted_at: null,
            activo: true,
            tipo: { in: [almacen_tipo.RECEPCION, almacen_tipo.PRINCIPAL] },
          },
          orderBy: { created_at: 'asc' },
        });
        targetAlmacenId = defaultWarehouse?.id;
      }

      if (!targetAlmacenId) {
        return {
          recomendacion: updated,
          borradorCompraCreado: null,
          aviso:
            'No se encontró almacén activo en la sucursal para generar borrador automático',
        };
      }

      let unitCost = Number(rec.producto.costo_promedio ?? 0);
      if (rec.proveedor_sugerido_id) {
        const agreement = await tx.producto_proveedor.findUnique({
          where: {
            producto_id_proveedor_id: {
              producto_id: rec.producto_id,
              proveedor_id: rec.proveedor_sugerido_id,
            },
          },
        });
        if (agreement) {
          unitCost = Number(agreement.costo_compra);
        }
      }

      const cantidad = dto.cantidadAjustada ?? rec.cantidad_sugerida_comprar;
      const borrador = await this.inventoryService.createDraftMovementInTx(tx, {
        negocioId: tenant.negocioId,
        sucursalId: rec.sucursal_id,
        usuarioId: tenant.usuarioId,
        tipo: movimiento_tipo.ENTRADA_COMPRA,
        almacenOrigenId: null,
        almacenDestinoId: targetAlmacenId,
        proveedorId: rec.proveedor_sugerido_id,
        motivo: `Reposición sugerida por IA (${rec.id.slice(0, 8)})`,
        codigoTransferencia: null,
        detalles: [
          {
            productoId: rec.producto_id,
            loteId: null,
            cantidad,
            costoUnitario: unitCost,
            descuentoUnitario: 0,
          },
        ],
      });

      return {
        recomendacion: updated,
        borradorCompraCreado: borrador,
        aviso: null,
      };
    });
  }

  // ==================== MOTOR DE ANÁLISIS PREDICTIVO ====================

  private async runAnalysisForBusiness(negocioId: string, dto: RunForecastDto) {
    const ventanaDias = dto.ventanaDias ?? 30;
    const diasCoberturaObjetivo = dto.diasCoberturaObjetivo ?? 14;

    const periodoFin = new Date();
    const periodoInicio = new Date();
    periodoInicio.setDate(periodoFin.getDate() - ventanaDias);

    const productos = await this.prisma.producto.findMany({
      where: { negocio_id: negocioId, deleted_at: null, activo: true },
      include: {
        producto_proveedor: {
          where: { proveedor: { deleted_at: null, activo: true } },
          include: {
            proveedor: {
              select: {
                id: true,
                razon_social: true,
                lead_time_promedio_dias: true,
              },
            },
          },
        },
      },
    });

    if (productos.length === 0) {
      return {
        clasificacionesAbcActualizadas: 0,
        politicasActualizadas: 0,
        recomendacionesGeneradas: [],
        proveedorExplicaciones: this.explanationGenerator.getStatus(),
      };
    }

    // 1. Obtener ventas emitidas por sucursal y producto. La venta es la fuente
    // comercial de demanda; el movimiento se reserva para la trazabilidad del stock.
    const sales = await this.prisma.venta.findMany({
      where: {
        negocio_id: negocioId,
        estado: venta_estado.EMITIDA,
        fecha_venta: { gte: periodoInicio },
        ...(dto.sucursalId ? { sucursal_id: dto.sucursalId } : {}),
      },
      include: {
        detalle_venta: true,
      },
    });

    // También consultar snapshots de cierre diario recientes para enriquecer densidad histórica
    const recentSnapshots =
      await this.prisma.cierre_inventario_periodo.findMany({
        where: {
          negocio_id: negocioId,
          fecha_cierre: { gte: periodoInicio },
          ...(dto.sucursalId ? { sucursal_id: dto.sucursalId } : {}),
        },
        select: {
          sucursal_id: true,
          fecha_cierre: true,
        },
      });

    const totalOutByProduct = new Map<string, number>();
    const outByBranchProduct = new Map<string, number>();
    const activeDaysByBranchProduct = new Map<string, Set<string>>();

    for (const sale of sales) {
      const dayKey = (sale.fecha_venta ?? new Date())
        .toISOString()
        .slice(0, 10);
      for (const det of sale.detalle_venta) {
        totalOutByProduct.set(
          det.producto_id,
          (totalOutByProduct.get(det.producto_id) ?? 0) + det.cantidad,
        );
        const bpKey = `${sale.sucursal_id}::${det.producto_id}`;
        outByBranchProduct.set(
          bpKey,
          (outByBranchProduct.get(bpKey) ?? 0) + det.cantidad,
        );

        const daysSet =
          activeDaysByBranchProduct.get(bpKey) ?? new Set<string>();
        daysSet.add(dayKey);
        activeDaysByBranchProduct.set(bpKey, daysSet);
      }
    }

    // 2. Clasificación ABC vía Stored Procedure (Pareto 80/20)
    await this.prisma.$queryRawUnsafe(
      `CALL sp_calcular_clasificacion_abc(?, ?, ?, @tot, @ca, @cb, @cc, @val);`,
      negocioId,
      ventanaDias,
      null,
    );

    const abcSaved = await this.prisma.clasificacion_abc.findMany({
      where: { negocio_id: negocioId },
      select: { producto_id: true, clase: true },
    });
    const abcClassMap = new Map<string, clasificacion_abc_clase>();
    for (const item of abcSaved) {
      abcClassMap.set(item.producto_id, item.clase);
    }

    // 3. Evaluar políticas ROP y generar recomendaciones por sucursal
    await this.prisma.$queryRawUnsafe(
      `CALL sp_calcular_politicas_reposicion_rop(?, ?, ?, ?, @pol, @dem, @reord, @prom);`,
      negocioId,
      null,
      ventanaDias,
      diasCoberturaObjetivo,
    );

    const allPoliticas = await this.prisma.politica_reposicion.findMany({
      where: {
        almacen: {
          sucursal: { negocio_id: negocioId },
        },
      },
    });
    const politicasActualizadas = allPoliticas.length;
    const politicasMap = new Map<
      string,
      {
        stock_seguridad: number | null;
        punto_reorden: number | null;
        stock_maximo: number | null;
      }
    >();
    for (const pol of allPoliticas) {
      politicasMap.set(`${pol.almacen_id}::${pol.producto_id}`, pol);
    }

    const sucursales = await this.prisma.sucursal.findMany({
      where: {
        negocio_id: negocioId,
        deleted_at: null,
        activo: true,
        ...(dto.sucursalId ? { id: dto.sucursalId } : {}),
      },
      include: {
        almacen: {
          where: { deleted_at: null, activo: true },
        },
      },
    });

    const recomendacionesGeneradas = [];

    for (const sucursal of sucursales) {
      if (sucursal.almacen.length === 0) {
        continue;
      }

      const almacenIds = sucursal.almacen.map((a) => a.id);
      const branchStocks = await this.prisma.stock_almacen.findMany({
        where: { almacen_id: { in: almacenIds } },
      });

      const stockByProduct = new Map<string, number>();
      for (const st of branchStocks) {
        const disp = Math.max(0, st.cantidad_actual - st.cantidad_reservada);
        stockByProduct.set(
          st.producto_id,
          (stockByProduct.get(st.producto_id) ?? 0) + disp,
        );
      }

      const branchSnapshotDays = new Set(
        recentSnapshots
          .filter((s) => s.sucursal_id === sucursal.id)
          .map((s) => s.fecha_cierre.toISOString().slice(0, 10)),
      ).size;

      for (const producto of productos) {
        const bpKey = `${sucursal.id}::${producto.id}`;
        const totalSold = outByBranchProduct.get(bpKey) ?? 0;
        const avgDailyDemand = totalSold / ventanaDias;

        // Elegir proveedor óptimo: preferente > menor lead time > menor costo
        const sortedSuppliers = [...producto.producto_proveedor].sort(
          (a, b) => {
            if (Boolean(a.es_preferente) !== Boolean(b.es_preferente)) {
              return a.es_preferente ? -1 : 1;
            }
            const ltA =
              a.lead_time_dias ?? a.proveedor.lead_time_promedio_dias ?? 3;
            const ltB =
              b.lead_time_dias ?? b.proveedor.lead_time_promedio_dias ?? 3;
            if (ltA !== ltB) return ltA - ltB;
            return Number(a.costo_compra) - Number(b.costo_compra);
          },
        );

        const bestAgreement = sortedSuppliers[0] ?? null;
        const leadTimeDias =
          bestAgreement?.lead_time_dias ??
          bestAgreement?.proveedor.lead_time_promedio_dias ??
          3;

        // Obtener los niveles calculados atómicamente por el Stored Procedure
        const primaryWarehouse =
          sucursal.almacen.find((a) => a.tipo === almacen_tipo.PRINCIPAL) ??
          sucursal.almacen[0];
        const polKey = `${primaryWarehouse.id}::${producto.id}`;
        const polCalculada = politicasMap.get(polKey);

        const stockSeguridad =
          polCalculada?.stock_seguridad ??
          Math.ceil(
            avgDailyDemand * Math.max(1, Math.round(leadTimeDias * 0.5)),
          );
        const puntoReorden =
          polCalculada?.punto_reorden ??
          Math.ceil(avgDailyDemand * leadTimeDias) + stockSeguridad;
        const stockMaximo =
          polCalculada?.stock_maximo ??
          puntoReorden + Math.ceil(avgDailyDemand * diasCoberturaObjetivo);

        const stockActual = stockByProduct.get(producto.id) ?? 0;
        const existingPending =
          await this.prisma.recomendacion_reposicion_ia.findFirst({
            where: {
              negocio_id: negocioId,
              sucursal_id: sucursal.id,
              producto_id: producto.id,
              estado: recomendacion_reposicion_ia_estado.PENDIENTE,
            },
          });

        if (avgDailyDemand <= 0 || stockActual > puntoReorden) {
          if (existingPending) {
            await this.prisma.recomendacion_reposicion_ia.update({
              where: { id: existingPending.id },
              data: {
                estado: recomendacion_reposicion_ia_estado.DESCARTADA,
                fecha_respuesta: new Date(),
              },
            });
          }
          continue;
        }

        const demandaProyectada = Math.ceil(
          avgDailyDemand * (leadTimeDias + diasCoberturaObjetivo),
        );
        const cantidadSugerida = Math.max(1, stockMaximo - stockActual);
        const activeSaleDays = activeDaysByBranchProduct.get(bpKey)?.size ?? 0;
        const dataPoints = activeSaleDays + branchSnapshotDays;

        let confianzaModelo = 0.68;
        if (dataPoints >= 15) confianzaModelo = 0.92;
        else if (dataPoints >= 6) confianzaModelo = 0.82;

        const diasCoberturaActual =
          avgDailyDemand > 0 ? stockActual / avgDailyDemand : 0;
        const claseAbc =
          abcClassMap.get(producto.id) ?? clasificacion_abc_clase.C;

        const { explanation } =
          await this.explanationGenerator.generateReplenishmentExplanation({
            productoNombre: producto.nombre,
            sku: producto.sku,
            sucursalNombre: sucursal.nombre,
            claseAbc,
            stockActual,
            demandaDiariaPromedio: avgDailyDemand,
            diasCoberturaActual,
            puntoReorden,
            stockSeguridad,
            cantidadSugerida,
            proveedorNombre: bestAgreement?.proveedor.razon_social ?? null,
            leadTimeDias,
            costoUnitarioReferencia: bestAgreement
              ? Number(bestAgreement.costo_compra)
              : null,
          });

        const recommendationData = {
          proveedor_sugerido_id: bestAgreement?.proveedor_id ?? null,
          stock_actual_evaluado: stockActual,
          demanda_proyectada_proximos_dias: demandaProyectada,
          cantidad_sugerida_comprar: cantidadSugerida,
          confianza_modelo: confianzaModelo,
          motivo_explicacion: explanation,
          estado: recomendacion_reposicion_ia_estado.PENDIENTE,
          fecha_generacion: new Date(),
          fecha_respuesta: null,
        };

        const rec = existingPending
          ? await this.prisma.recomendacion_reposicion_ia.update({
              where: { id: existingPending.id },
              data: recommendationData,
              include: {
                producto: { select: { id: true, nombre: true, sku: true } },
                proveedor: { select: { id: true, razon_social: true } },
              },
            })
          : await this.prisma.recomendacion_reposicion_ia.create({
              data: {
                negocio_id: negocioId,
                sucursal_id: sucursal.id,
                producto_id: producto.id,
                ...recommendationData,
              },
              include: {
                producto: { select: { id: true, nombre: true, sku: true } },
                proveedor: { select: { id: true, razon_social: true } },
              },
            });

        recomendacionesGeneradas.push(rec);
      }
    }

    return {
      clasificacionesAbcActualizadas: abcSaved.length,
      politicasActualizadas,
      recomendacionesGeneradas,
      proveedorExplicaciones: this.explanationGenerator.getStatus(),
    };
  }
}
