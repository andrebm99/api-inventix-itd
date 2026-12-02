import { ApiProperty, ApiPropertyOptional } from '@nestjs/swagger';
import { recomendacion_reposicion_ia_estado } from '@prisma/client';
import { IsBoolean, IsEnum, IsInt, IsOptional, IsString, IsUUID, Max, Min } from 'class-validator';

export class RunForecastDto {
  @ApiPropertyOptional({
    example: 30,
    default: 30,
    minimum: 7,
    maximum: 180,
    description: 'Ventana histórica en días para analizar demanda y clasificación ABC',
  })
  @IsOptional()
  @IsInt()
  @Min(7)
  @Max(180)
  ventanaDias?: number;

  @ApiPropertyOptional({
    example: 14,
    default: 14,
    minimum: 3,
    maximum: 90,
    description: 'Días objetivo de cobertura al calcular la cantidad sugerida',
  })
  @IsOptional()
  @IsInt()
  @Min(3)
  @Max(90)
  diasCoberturaObjetivo?: number;

  @ApiPropertyOptional({ format: 'uuid', description: 'Limitar análisis a una sucursal específica' })
  @IsOptional()
  @IsUUID()
  sucursalId?: string;
}

export enum DecisionRecomendacion {
  ACEPTADA = 'ACEPTADA',
  DESCARTADA = 'DESCARTADA',
}

export class DecideRecommendationDto {
  @ApiProperty({ enum: DecisionRecomendacion })
  @IsEnum(DecisionRecomendacion)
  decision: DecisionRecomendacion;

  @ApiPropertyOptional({
    format: 'uuid',
    description:
      'Almacén destino para el borrador ENTRADA_COMPRA si se acepta (si se omite, elige RECEPCION o PRINCIPAL de la sucursal)',
  })
  @IsOptional()
  @IsUUID()
  almacenDestinoId?: string;

  @ApiPropertyOptional({
    example: 50,
    minimum: 1,
    description: 'Permite al comerciante ajustar la cantidad sugerida al aceptar',
  })
  @IsOptional()
  @IsInt()
  @Min(1)
  cantidadAjustada?: number;
}

export type RecommendationStatusFilter = recomendacion_reposicion_ia_estado;

export class ListPoliticasQueryDto {
  @ApiPropertyOptional({ format: 'uuid' })
  @IsOptional()
  @IsUUID()
  almacenId?: string;

  @ApiPropertyOptional({ format: 'uuid' })
  @IsOptional()
  @IsUUID()
  categoriaId?: string;

  @ApiPropertyOptional({
    description: 'Estado de reposición: TODOS, SIN_STOCK, REPONER, OPTIMO, SOBRESTOCK',
    enum: ['TODOS', 'SIN_STOCK', 'REPONER', 'OPTIMO', 'SOBRESTOCK'],
    default: 'TODOS',
  })
  @IsOptional()
  @IsString()
  estado?: string;

  @ApiPropertyOptional({
    description: 'Búsqueda por producto, SKU, código de barras o proveedor',
  })
  @IsOptional()
  @IsString()
  search?: string;

  @ApiPropertyOptional({
    description: 'Criterio de ordenamiento',
    enum: [
      'URGENCIA_DESC',
      'STOCK_ASC',
      'STOCK_DESC',
      'PRODUCTO_ASC',
      'SUGERIDO_DESC',
      'ALMACEN_ASC',
    ],
    default: 'URGENCIA_DESC',
  })
  @IsOptional()
  @IsString()
  ordenarPor?: string;

  @ApiPropertyOptional({ default: 1 })
  @IsOptional()
  @IsInt()
  @Min(1)
  page?: number;

  @ApiPropertyOptional({ default: 10 })
  @IsOptional()
  @IsInt()
  @Min(1)
  limit?: number;

  @ApiPropertyOptional({ default: true })
  @IsOptional()
  @IsBoolean()
  paginate?: boolean;
}

export class ListAbcQueryDto {
  @ApiPropertyOptional({
    description: 'Filtrar por clase ABC: TODOS, A, B, C',
    enum: ['TODOS', 'A', 'B', 'C'],
    default: 'TODOS',
  })
  @IsOptional()
  @IsString()
  clase?: string;

  @ApiPropertyOptional({ format: 'uuid', description: 'Filtrar por categoría' })
  @IsOptional()
  @IsUUID()
  categoriaId?: string;

  @ApiPropertyOptional({
    description: 'Búsqueda por producto, SKU o código de barras',
  })
  @IsOptional()
  @IsString()
  search?: string;

  @ApiPropertyOptional({
    description: 'Criterio de ordenamiento',
    enum: ['VALOR_DESC', 'VALOR_ASC', 'PARTICIPACION_DESC', 'PRODUCTO_ASC', 'CLASE_ASC'],
    default: 'VALOR_DESC',
  })
  @IsOptional()
  @IsString()
  ordenarPor?: string;

  @ApiPropertyOptional({ default: 1 })
  @IsOptional()
  @IsInt()
  @Min(1)
  page?: number;

  @ApiPropertyOptional({ default: 10 })
  @IsOptional()
  @IsInt()
  @Min(1)
  limit?: number;

  @ApiPropertyOptional({ default: true })
  @IsOptional()
  @IsBoolean()
  paginate?: boolean;
}

export class ListPronosticosQueryDto {
  @ApiPropertyOptional({ format: 'uuid', description: 'Filtrar por producto específico' })
  @IsOptional()
  @IsUUID()
  productoId?: string;

  @ApiPropertyOptional({
    description: 'Horizonte de proyección en días (ej. 30, 60, 90; clamped 7 a 180)',
    default: 30,
  })
  @IsOptional()
  @IsInt()
  @Min(7)
  @Max(180)
  horizonteDias?: number;

  @ApiPropertyOptional({
    description: 'Ventana histórica analizada en días (ej. 60, 90; clamped 14 a 365)',
    default: 60,
  })
  @IsOptional()
  @IsInt()
  @Min(14)
  @Max(365)
  ventanaHistoricaDias?: number;

  @ApiPropertyOptional({ format: 'uuid', description: 'Filtrar por categoría' })
  @IsOptional()
  @IsUUID()
  categoriaId?: string;

  @ApiPropertyOptional({
    description: 'Riesgo de quiebre: TODOS, QUIEBRE_INMINENTE, SIN_STOCK, CUBIERTO',
    enum: ['TODOS', 'QUIEBRE_INMINENTE', 'SIN_STOCK', 'CUBIERTO'],
    default: 'TODOS',
  })
  @IsOptional()
  @IsString()
  riesgoQuiebre?: string;

  @ApiPropertyOptional({
    description: 'Búsqueda por producto, SKU o código de barras',
  })
  @IsOptional()
  @IsString()
  search?: string;

  @ApiPropertyOptional({
    description: 'Criterio de ordenamiento',
    enum: ['QUIEBRE_ASC', 'DEMANDA_DESC', 'DEFICIT_DESC', 'PRODUCTO_ASC', 'COBERTURA_ASC'],
    default: 'QUIEBRE_ASC',
  })
  @IsOptional()
  @IsString()
  ordenarPor?: string;

  @ApiPropertyOptional({ default: 1 })
  @IsOptional()
  @IsInt()
  @Min(1)
  page?: number;

  @ApiPropertyOptional({ default: 10 })
  @IsOptional()
  @IsInt()
  @Min(1)
  limit?: number;

  @ApiPropertyOptional({ default: true })
  @IsOptional()
  @IsBoolean()
  paginate?: boolean;
}



