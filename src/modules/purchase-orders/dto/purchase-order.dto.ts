import { ApiProperty, ApiPropertyOptional } from '@nestjs/swagger';
import { orden_compra_estado } from '@prisma/client';
import { Type } from 'class-transformer';
import {
  IsDateString,
  IsEnum,
  IsInt,
  IsNumber,
  IsOptional,
  IsString,
  IsUUID,
  Min,
} from 'class-validator';

export class ListPurchaseOrdersQueryDto {
  @ApiPropertyOptional({ format: 'uuid', description: 'Filtrar por sucursal específica' })
  @IsOptional()
  @IsUUID()
  sucursalId?: string;

  @ApiPropertyOptional({
    enum: orden_compra_estado,
    description: 'Estado de la orden: PENDIENTE, APROBADA, PROCESADA, CANCELADA',
  })
  @IsOptional()
  @IsEnum(orden_compra_estado)
  estado?: orden_compra_estado;

  @ApiPropertyOptional({ example: '2026-11-01', description: 'Fecha inicio YYYY-MM-DD' })
  @IsOptional()
  @IsDateString()
  fechaDesde?: string;

  @ApiPropertyOptional({ example: '2026-11-30', description: 'Fecha fin YYYY-MM-DD' })
  @IsOptional()
  @IsDateString()
  fechaHasta?: string;

  @ApiPropertyOptional({ description: 'Búsqueda por código de orden o notas' })
  @IsOptional()
  @IsString()
  search?: string;

  @ApiPropertyOptional({
    enum: ['FECHA_DESC', 'FECHA_ASC', 'CODIGO_ASC', 'CODIGO_DESC'],
    default: 'FECHA_DESC',
  })
  @IsOptional()
  @IsString()
  ordenarPor?: string = 'FECHA_DESC';

  @ApiPropertyOptional({ default: 1, minimum: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  @Min(1)
  page?: number = 1;

  @ApiPropertyOptional({ default: 10, minimum: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  @Min(1)
  limit?: number = 10;
}

export class UpdatePurchaseOrderStatusDto {
  @ApiProperty({
    enum: orden_compra_estado,
    description: 'Nuevo estado: PENDIENTE, APROBADA, PROCESADA, CANCELADA',
  })
  @IsEnum(orden_compra_estado)
  estado: orden_compra_estado;

  @ApiPropertyOptional({ description: 'Observación o motivo del cambio de estado' })
  @IsOptional()
  @IsString()
  observaciones?: string;
}

export class UpdateItemSupplierDto {
  @ApiPropertyOptional({
    format: 'uuid',
    description: 'ID del nuevo proveedor sugerido (o null para quitar asignación)',
  })
  @IsOptional()
  @IsUUID()
  proveedorId?: string | null;
}

export class UpdateItemQuantityDto {
  @ApiProperty({ example: 10, minimum: 1, description: 'Nueva cantidad sugerida planificada' })
  @Type(() => Number)
  @IsInt()
  @Min(1)
  cantidadSugerida: number;
}

export class UpdateItemCostDto {
  @ApiProperty({ example: 15.5, minimum: 0, description: 'Nuevo costo unitario estimado' })
  @Type(() => Number)
  @IsNumber({ maxDecimalPlaces: 4 })
  @Min(0)
  costoUnitarioEstimado: number;
}

export class AddItemToOrderDto {
  @ApiProperty({ format: 'uuid', description: 'ID del producto a pedir' })
  @IsUUID()
  productoId: string;

  @ApiProperty({ example: 10, minimum: 1, description: 'Cantidad sugerida a pedir' })
  @Type(() => Number)
  @IsInt()
  @Min(1)
  cantidadSugerida: number;

  @ApiPropertyOptional({ format: 'uuid', description: 'ID del proveedor sugerido (opcional)' })
  @IsOptional()
  @IsUUID()
  proveedorId?: string | null;

  @ApiPropertyOptional({ example: 12.5, description: 'Costo unitario estimado (opcional)' })
  @IsOptional()
  @Type(() => Number)
  @IsNumber({ maxDecimalPlaces: 4 })
  @Min(0)
  costoUnitarioEstimado?: number;

  @ApiPropertyOptional({ format: 'uuid', description: 'ID de sucursal objetivo' })
  @IsOptional()
  @IsUUID()
  sucursalId?: string;

  @ApiPropertyOptional({ enum: ['MANUAL', 'SUGERENCIA_IA', 'SISTEMA_ROP'], default: 'MANUAL' })
  @IsOptional()
  @IsString()
  origen?: 'MANUAL' | 'SUGERENCIA_IA' | 'SISTEMA_ROP';

  @ApiPropertyOptional({ format: 'uuid', description: 'ID de la recomendación IA si aplica' })
  @IsOptional()
  @IsUUID()
  recomendacionIaId?: string | null;

  @ApiPropertyOptional({ example: 'Pedido generado por déficit o reposición sugerida' })
  @IsOptional()
  @IsString()
  notas?: string;
}
