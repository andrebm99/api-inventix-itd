import {
  Body,
  Controller,
  Get,
  Param,
  ParseBoolPipe,
  ParseEnumPipe,
  ParseIntPipe,
  ParseUUIDPipe,
  Post,
  Query,
} from '@nestjs/common';
import { ApiOperation, ApiQuery, ApiTags } from '@nestjs/swagger';
import { recomendacion_reposicion_ia_estado } from '@prisma/client';
import { CurrentTenant } from '../../core/decorators/current-tenant.decorator.js';
import { TenantAuth } from '../../core/decorators/tenant-auth.decorator.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import { AiAssistantService } from './ai-assistant.service.js';
import {
  DecideRecommendationDto,
  ListAbcQueryDto,
  ListPoliticasQueryDto,
  ListPronosticosQueryDto,
  RunForecastDto,
} from './dto/ai-assistant.dto.js';

@ApiTags('Asistente Predictivo IA')
@Controller('ia')
export class AiAssistantController {
  constructor(private readonly aiAssistantService: AiAssistantService) {}

  @TenantAuth('ia:read')
  @Get('proveedor')
  @ApiOperation({
    summary: 'Consultar si Gemini está configurado o si se usa el fallback',
  })
  getProviderStatus() {
    return this.aiAssistantService.getProviderStatus();
  }

  @TenantAuth('ia:decide')
  @Post('proveedor/probar')
  @ApiOperation({
    summary:
      'Realizar una solicitud mínima real a Gemini para validar la conexión',
  })
  testProviderConnection() {
    return this.aiAssistantService.testProviderConnection();
  }

  @TenantAuth('ia:read')
  @Get('recomendaciones')
  @ApiOperation({ summary: 'Listar recomendaciones de reposición IA' })
  @ApiQuery({
    name: 'estado',
    required: false,
    enum: recomendacion_reposicion_ia_estado,
  })
  @ApiQuery({ name: 'sucursalId', required: false, type: String })
  listRecommendations(
    @CurrentTenant() tenant: TenantContext,
    @Query(
      'estado',
      new ParseEnumPipe(recomendacion_reposicion_ia_estado, { optional: true }),
    )
    estado?: recomendacion_reposicion_ia_estado,
    @Query('sucursalId', new ParseUUIDPipe({ optional: true }))
    sucursalId?: string,
  ) {
    return this.aiAssistantService.listRecommendations(tenant.negocioId, {
      estado,
      sucursalId,
    });
  }

  @TenantAuth('ia:read')
  @Get('pronosticos')
  @ApiOperation({
    summary:
      'Consultar pronósticos de demanda, velocidad diaria, cobertura, fecha estimada de quiebre y serie histórica semanal',
  })
  @ApiQuery({ name: 'productoId', required: false, type: String })
  @ApiQuery({ name: 'horizonteDias', required: false, type: Number })
  @ApiQuery({ name: 'ventanaHistoricaDias', required: false, type: Number })
  @ApiQuery({ name: 'categoriaId', required: false, type: String })
  @ApiQuery({
    name: 'riesgoQuiebre',
    required: false,
    enum: ['TODOS', 'QUIEBRE_INMINENTE', 'SIN_STOCK', 'CUBIERTO'],
  })
  @ApiQuery({ name: 'search', required: false, type: String })
  @ApiQuery({
    name: 'ordenarPor',
    required: false,
    enum: [
      'QUIEBRE_ASC',
      'DEMANDA_DESC',
      'DEFICIT_DESC',
      'PRODUCTO_ASC',
      'COBERTURA_ASC',
    ],
  })
  @ApiQuery({ name: 'page', required: false, type: Number })
  @ApiQuery({ name: 'limit', required: false, type: Number })
  @ApiQuery({ name: 'paginate', required: false, type: Boolean })
  listForecasts(
    @CurrentTenant() tenant: TenantContext,
    @Query('productoId', new ParseUUIDPipe({ optional: true }))
    productoId?: string,
    @Query('horizonteDias', new ParseIntPipe({ optional: true }))
    horizonteDias?: number,
    @Query('ventanaHistoricaDias', new ParseIntPipe({ optional: true }))
    ventanaHistoricaDias?: number,
    @Query('categoriaId', new ParseUUIDPipe({ optional: true }))
    categoriaId?: string,
    @Query('riesgoQuiebre') riesgoQuiebre?: string,
    @Query('search') search?: string,
    @Query('ordenarPor') ordenarPor?: string,
    @Query('page', new ParseIntPipe({ optional: true })) page?: number,
    @Query('limit', new ParseIntPipe({ optional: true })) limit?: number,
    @Query('paginate', new ParseBoolPipe({ optional: true }))
    paginate?: boolean,
  ) {
    return this.aiAssistantService.listForecasts(tenant.negocioId, {
      productoId,
      horizonteDias,
      ventanaHistoricaDias,
      categoriaId,
      riesgoQuiebre,
      search,
      ordenarPor,
      page,
      limit,
      paginate,
    });
  }

  @TenantAuth('ia:read')
  @Get('clasificacion-abc')
  @ApiOperation({
    summary:
      'Consultar clasificación ABC calculada con curva de Pareto, KPIs y paginación server-side',
  })
  @ApiQuery({ name: 'clase', required: false, enum: ['TODOS', 'A', 'B', 'C'] })
  @ApiQuery({ name: 'categoriaId', required: false, type: String })
  @ApiQuery({ name: 'search', required: false, type: String })
  @ApiQuery({
    name: 'ordenarPor',
    required: false,
    enum: [
      'VALOR_DESC',
      'VALOR_ASC',
      'PARTICIPACION_DESC',
      'PRODUCTO_ASC',
      'CLASE_ASC',
    ],
  })
  @ApiQuery({ name: 'page', required: false, type: Number })
  @ApiQuery({ name: 'limit', required: false, type: Number })
  @ApiQuery({ name: 'paginate', required: false, type: Boolean })
  listAbcClassification(
    @CurrentTenant() tenant: TenantContext,
    @Query('clase') clase?: string,
    @Query('categoriaId', new ParseUUIDPipe({ optional: true }))
    categoriaId?: string,
    @Query('search') search?: string,
    @Query('ordenarPor') ordenarPor?: string,
    @Query('page', new ParseIntPipe({ optional: true })) page?: number,
    @Query('limit', new ParseIntPipe({ optional: true })) limit?: number,
    @Query('paginate', new ParseBoolPipe({ optional: true }))
    paginate?: boolean,
  ) {
    return this.aiAssistantService.listAbcClassification(tenant.negocioId, {
      clase,
      categoriaId,
      search,
      ordenarPor,
      page,
      limit,
      paginate,
    });
  }

  @TenantAuth('ia:read')
  @Get('politicas-reposicion')
  @ApiOperation({
    summary:
      'Consultar puntos de reorden (ROP), stock en tiempo real, proveedor óptimo y sugerencias de compra paginadas',
  })
  @ApiQuery({ name: 'almacenId', required: false, type: String })
  @ApiQuery({ name: 'categoriaId', required: false, type: String })
  @ApiQuery({
    name: 'estado',
    required: false,
    enum: ['TODOS', 'SIN_STOCK', 'REPONER', 'OPTIMO', 'SOBRESTOCK'],
  })
  @ApiQuery({ name: 'search', required: false, type: String })
  @ApiQuery({
    name: 'ordenarPor',
    required: false,
    enum: [
      'URGENCIA_DESC',
      'STOCK_ASC',
      'STOCK_DESC',
      'PRODUCTO_ASC',
      'SUGERIDO_DESC',
      'ALMACEN_ASC',
    ],
  })
  @ApiQuery({ name: 'page', required: false, type: Number })
  @ApiQuery({ name: 'limit', required: false, type: Number })
  @ApiQuery({ name: 'paginate', required: false, type: Boolean })
  listPolicies(
    @CurrentTenant() tenant: TenantContext,
    @Query('almacenId', new ParseUUIDPipe({ optional: true }))
    almacenId?: string,
    @Query('categoriaId', new ParseUUIDPipe({ optional: true }))
    categoriaId?: string,
    @Query('estado') estado?: string,
    @Query('search') search?: string,
    @Query('ordenarPor') ordenarPor?: string,
    @Query('page', new ParseIntPipe({ optional: true })) page?: number,
    @Query('limit', new ParseIntPipe({ optional: true })) limit?: number,
    @Query('paginate', new ParseBoolPipe({ optional: true }))
    paginate?: boolean,
  ) {
    return this.aiAssistantService.listPolicies(tenant.negocioId, {
      almacenId,
      categoriaId,
      estado,
      search,
      ordenarPor,
      page,
      limit,
      paginate,
    });
  }

  @TenantAuth('ia:decide')
  @Post('analizar')
  @ApiOperation({
    summary:
      'Ejecutar análisis ABC, cálculo ROP y generación de recomendaciones IA bajo demanda',
  })
  runAnalysis(
    @CurrentTenant() tenant: TenantContext,
    @Body() dto: RunForecastDto,
  ) {
    return this.aiAssistantService.runAnalysis(tenant, dto);
  }

  @TenantAuth('ia:decide')
  @Post('recomendaciones/:id/decidir')
  @ApiOperation({
    summary:
      'Aceptar o descartar recomendación (Human-in-the-Loop; al aceptar genera borrador ENTRADA_COMPRA)',
  })
  decideRecommendation(
    @CurrentTenant() tenant: TenantContext,
    @Param('id', ParseUUIDPipe) id: string,
    @Body() dto: DecideRecommendationDto,
  ) {
    return this.aiAssistantService.decideRecommendation(tenant, id, dto);
  }
}
