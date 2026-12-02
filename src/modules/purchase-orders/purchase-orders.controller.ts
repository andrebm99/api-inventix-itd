import {
  Body,
  Controller,
  Get,
  Param,
  ParseUUIDPipe,
  Patch,
  Query,
} from '@nestjs/common';
import { ApiOperation, ApiTags } from '@nestjs/swagger';
import { CurrentTenant } from '../../core/decorators/current-tenant.decorator.js';
import { TenantAuth } from '../../core/decorators/tenant-auth.decorator.js';
import type { TenantContext } from '../../core/types/auth.types.js';
import {
  AddItemToOrderDto,
  ListPurchaseOrdersQueryDto,
  UpdateItemCostDto,
  UpdateItemQuantityDto,
  UpdateItemSupplierDto,
  UpdatePurchaseOrderStatusDto,
} from './dto/purchase-order.dto.js';
import { PurchaseOrdersService } from './purchase-orders.service.js';
import { Post } from '@nestjs/common';

@ApiTags('Órdenes de Compra (Planificación)')
@Controller('ordenes-compra')
export class PurchaseOrdersController {
  constructor(private readonly purchaseOrdersService: PurchaseOrdersService) {}

  /**
   * 1. Listar órdenes con paginación y ordenamiento según página
   */
  @TenantAuth('inventario:read')
  @Get()
  @ApiOperation({ summary: 'Listar órdenes de compra con paginación y filtros' })
  listOrders(
    @CurrentTenant() tenant: TenantContext,
    @Query() query: ListPurchaseOrdersQueryDto,
  ) {
    return this.purchaseOrdersService.listOrders(tenant.negocioId, query);
  }

  /**
   * 2. Detalle de la orden: separado y agrupado por proveedores afines
   */
  @TenantAuth('inventario:read')
  @Get(':id')
  @ApiOperation({
    summary: 'Obtener detalle de la orden con productos agrupados por proveedor sugerido',
  })
  getOrderDetail(
    @CurrentTenant() tenant: TenantContext,
    @Param('id', ParseUUIDPipe) id: string,
  ) {
    return this.purchaseOrdersService.getOrderDetail(tenant.negocioId, id);
  }

  /**
   * 3. Cambio de estado de la orden (PENDIENTE, APROBADA, PROCESADA, CANCELADA)
   */
  @TenantAuth('inventario:approve')
  @Patch(':id/estado')
  @ApiOperation({ summary: 'Actualizar estado de la orden de compra' })
  updateOrderStatus(
    @CurrentTenant() tenant: TenantContext,
    @Param('id', ParseUUIDPipe) id: string,
    @Body() dto: UpdatePurchaseOrderStatusDto,
  ) {
    return this.purchaseOrdersService.updateOrderStatus(tenant, id, dto);
  }

  /**
   * 4. Cambio de proveedor dentro de los productos (detalle)
   */
  @TenantAuth('inventario:write')
  @Patch(':orderId/items/:itemId/proveedor')
  @ApiOperation({ summary: 'Cambiar el proveedor sugerido de un producto de la orden' })
  updateItemSupplier(
    @CurrentTenant() tenant: TenantContext,
    @Param('orderId', ParseUUIDPipe) orderId: string,
    @Param('itemId', ParseUUIDPipe) itemId: string,
    @Body() dto: UpdateItemSupplierDto,
  ) {
    return this.purchaseOrdersService.updateItemSupplier(tenant, orderId, itemId, dto);
  }

  /**
   * 5. Cambio de cantidades de los productos (detalle)
   */
  @TenantAuth('inventario:write')
  @Patch(':orderId/items/:itemId/cantidad')
  @ApiOperation({ summary: 'Modificar la cantidad planificada de un producto de la orden' })
  updateItemQuantity(
    @CurrentTenant() tenant: TenantContext,
    @Param('orderId', ParseUUIDPipe) orderId: string,
    @Param('itemId', ParseUUIDPipe) itemId: string,
    @Body() dto: UpdateItemQuantityDto,
  ) {
    return this.purchaseOrdersService.updateItemQuantity(tenant, orderId, itemId, dto);
  }

  /**
   * 6. Cambio de costo de los productos (detalle)
   */
  @TenantAuth('inventario:write')
  @Patch(':orderId/items/:itemId/costo')
  @ApiOperation({ summary: 'Modificar el costo unitario estimado de un producto de la orden' })
  updateItemCost(
    @CurrentTenant() tenant: TenantContext,
    @Param('orderId', ParseUUIDPipe) orderId: string,
    @Param('itemId', ParseUUIDPipe) itemId: string,
    @Body() dto: UpdateItemCostDto,
  ) {
    return this.purchaseOrdersService.updateItemCost(tenant, orderId, itemId, dto);
  }

  /**
   * 7. Agregar producto a la orden de compra pendiente del día (o crearla)
   */
  @TenantAuth('inventario:write')
  @Post('items')
  @ApiOperation({ summary: 'Agregar un producto a la orden de compra pendiente consolidada' })
  addItemToOrder(
    @CurrentTenant() tenant: TenantContext,
    @Body() dto: AddItemToOrderDto,
  ) {
    return this.purchaseOrdersService.addItemToActiveOrder(tenant, dto);
  }
}
