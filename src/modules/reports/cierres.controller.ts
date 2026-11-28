import { Body, Controller, Post } from '@nestjs/common';
import { ApiOperation, ApiTags } from '@nestjs/swagger';
import { CurrentTenant } from '../../core/decorators/current-tenant.decorator.js';
import { TenantAuth } from '../../core/decorators/tenant-auth.decorator.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import { ReportsService } from './reports.service.js';

@ApiTags('Cierres de Inventario')
@Controller('cierres')
export class CierresController {
  constructor(private readonly reportsService: ReportsService) {}

  @TenantAuth('reporte:read')
  @Post('ejecutar')
  @ApiOperation({
    summary: 'Ejecutar snapshot formal de cierre de inventario (diario o mensual)',
  })
  ejecutarCierre(
    @CurrentTenant() tenant: TenantContext,
    @Body()
    body?: {
      almacenId?: string;
      fechaCierre?: string;
      tipoPeriodo?: string;
      observaciones?: string;
      sobrescribir?: boolean;
    },
  ) {
    return this.reportsService.ejecutarCierreInventario(tenant, body);
  }
}
