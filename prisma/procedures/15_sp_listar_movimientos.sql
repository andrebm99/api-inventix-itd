-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_listar_movimientos
-- DESCRIPCIÓN: Consulta el listado paginado y enriquecido de movimientos de Kárdex:
--   1. Valida multi-inquilino (negocio_id activo).
--   2. Sanitiza y normaliza parámetros (' ' -> NULL con NULLIF(TRIM())).
--   3. Normaliza p_fecha_hasta a las 23:59:59 si viene sin componente horaria.
--   4. Paginación segura mediante LIMIT y OFFSET con límites acotados (1 a 500 filas).
--   5. Filtros opcionales: sucursal, almacén (origen o destino), tipo, estado,
--      producto_id, proveedor_id, rango de fechas y búsqueda textual.
--   6. Agrega métricas consolidadas en una sola pasada:
--      - total_items (líneas de detalle)
--      - total_unidades (suma de cantidades físicas)
--      - costo_total_movimiento (valorización total calculada)
--      - detalles_json (JSON con productos, SKU, lotes y cantidades)
--   7. Correlativo continuo (ROW_NUMBER() OVER) y total_registros (COUNT(*) OVER).
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_listar_movimientos`;

DELIMITER $$

CREATE PROCEDURE `sp_listar_movimientos`(
    IN p_negocio_id CHAR(36),
    IN p_sucursal_id CHAR(36),
    IN p_almacen_id CHAR(36),          -- Coincide con origen o destino
    IN p_tipo VARCHAR(30),              -- ENTRADA_COMPRA, TRASLADO_INTERNO, SALIDA_VENTA, SALIDA_MERMA, AJUSTE_INVENTARIO
    IN p_estado VARCHAR(20),            -- BORRADOR, APROBADO, COMPLETADO, ANULADO
    IN p_producto_id CHAR(36),          -- Filtra si el movimiento contiene este producto
    IN p_proveedor_id CHAR(36),
    IN p_fecha_desde DATETIME,
    IN p_fecha_hasta DATETIME,
    IN p_search VARCHAR(100),           -- Búsqueda en motivo, código TRF, SKU o producto
    IN p_ordenar_por VARCHAR(30),       -- 'FECHA_DESC', 'FECHA_ASC', 'TIPO_ASC', 'ESTADO_ASC'
    IN p_limite INT,                    -- Filas por página (clamped 1 a 500, default 10)
    IN p_offset INT                     -- Desplazamiento (default 0)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_sucursal_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_tipo VARCHAR(30);
    DECLARE v_estado VARCHAR(20);
    DECLARE v_producto_id CHAR(36);
    DECLARE v_proveedor_id CHAR(36);
    DECLARE v_fecha_desde DATETIME;
    DECLARE v_fecha_hasta DATETIME;
    DECLARE v_search VARCHAR(100);
    DECLARE v_ordenar_por VARCHAR(30);
    DECLARE v_limite INT;
    DECLARE v_offset INT;

    DECLARE v_negocio_valido INT DEFAULT 0;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_sucursal_id = NULLIF(TRIM(p_sucursal_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_tipo = UPPER(NULLIF(TRIM(p_tipo), ''));
    SET v_estado = UPPER(NULLIF(TRIM(p_estado), ''));
    SET v_producto_id = NULLIF(TRIM(p_producto_id), '');
    SET v_proveedor_id = NULLIF(TRIM(p_proveedor_id), '');
    SET v_fecha_desde = p_fecha_desde;
    SET v_fecha_hasta = p_fecha_hasta;
    SET v_search = NULLIF(TRIM(p_search), '');
    SET v_ordenar_por = UPPER(COALESCE(NULLIF(TRIM(p_ordenar_por), ''), 'FECHA_DESC'));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar movimientos';
    END IF;

    -- Validar que el negocio exista y esté activo
    SELECT COUNT(*) INTO v_negocio_valido
      FROM negocio
     WHERE id = v_negocio_id
       AND activo = 1;

    IF v_negocio_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El negocio no existe o se encuentra inactivo';
    END IF;

    -- Normalizar fecha fin a las 23:59:59 si viene solo fecha o con hora 00:00:00
    IF v_fecha_hasta IS NOT NULL AND TIME(v_fecha_hasta) = '00:00:00' THEN
        SET v_fecha_hasta = DATE_ADD(DATE(v_fecha_hasta), INTERVAL '23:59:59' HOUR_SECOND);
    END IF;

    IF v_fecha_desde IS NOT NULL AND v_fecha_hasta IS NOT NULL AND v_fecha_desde > v_fecha_hasta THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La fecha inicial no puede ser mayor que la fecha final';
    END IF;

    -- Protección contra desbordamiento o valores negativos en límites de paginación
    SET v_limite = LEAST(GREATEST(COALESCE(p_limite, 10), 1), 500);
    SET v_offset = GREATEST(COALESCE(p_offset, 0), 0);

    -- 2. Consulta Paginada Principal
    WITH movimientos_base AS (
        SELECT
            m.id,
            m.negocio_id,
            m.sucursal_id,
            s.nombre AS sucursal_nombre,
            m.almacen_origen_id,
            ao.nombre AS almacen_origen_nombre,
            ao.tipo AS almacen_origen_tipo,
            m.almacen_destino_id,
            ad.nombre AS almacen_destino_nombre,
            ad.tipo AS almacen_destino_tipo,
            m.proveedor_id,
            prv.razon_social AS proveedor_nombre,
            prv.ruc AS proveedor_ruc,
            m.usuario_creador_id AS usuario_id,
            u.nombre AS usuario_nombre,
            u.correo AS usuario_correo,
            m.tipo,
            m.estado,
            m.motivo,
            m.codigo_transferencia,
            m.movimiento_reverso_id,
            m.fecha_registro,
            m.fecha_aplicacion
        FROM movimiento m
        INNER JOIN sucursal s ON s.id = m.sucursal_id
        INNER JOIN usuario u ON u.id = m.usuario_creador_id
        LEFT JOIN almacen ao ON ao.id = m.almacen_origen_id
        LEFT JOIN almacen ad ON ad.id = m.almacen_destino_id
        LEFT JOIN proveedor prv ON prv.id = m.proveedor_id
        WHERE m.negocio_id = v_negocio_id
          AND (v_sucursal_id IS NULL OR m.sucursal_id = v_sucursal_id)
          AND (
              v_almacen_id IS NULL
              OR m.almacen_origen_id = v_almacen_id
              OR m.almacen_destino_id = v_almacen_id
          )
          AND (v_tipo IS NULL OR v_tipo = 'TODOS' OR m.tipo = v_tipo)
          AND (v_estado IS NULL OR v_estado = 'TODOS' OR m.estado = v_estado)
          AND (v_proveedor_id IS NULL OR m.proveedor_id = v_proveedor_id)
          AND (v_fecha_desde IS NULL OR m.fecha_registro >= v_fecha_desde)
          AND (v_fecha_hasta IS NULL OR m.fecha_registro <= v_fecha_hasta)
          AND (
              v_producto_id IS NULL
              OR EXISTS (
                  SELECT 1
                    FROM detalle_movimiento dm_p
                   WHERE dm_p.movimiento_id = m.id
                     AND dm_p.producto_id = v_producto_id
              )
          )
          AND (
              v_search IS NULL
              OR m.motivo LIKE CONCAT('%', v_search, '%')
              OR m.codigo_transferencia LIKE CONCAT('%', v_search, '%')
              OR prv.razon_social LIKE CONCAT('%', v_search, '%')
              OR EXISTS (
                  SELECT 1
                    FROM detalle_movimiento dm_s
                    INNER JOIN producto p_s ON p_s.id = dm_s.producto_id
                    LEFT JOIN producto_lote pl_s ON pl_s.id = dm_s.lote_id
                   WHERE dm_s.movimiento_id = m.id
                     AND (
                         p_s.nombre LIKE CONCAT('%', v_search, '%')
                         OR p_s.sku LIKE CONCAT('%', v_search, '%')
                         OR p_s.codigo_barras LIKE CONCAT('%', v_search, '%')
                         OR pl_s.codigo_lote LIKE CONCAT('%', v_search, '%')
                     )
              )
          )
    ),
    movimientos_agregados AS (
        SELECT
            mb.*,
            COALESCE(agg.total_items, 0) AS total_items,
            COALESCE(agg.total_unidades, 0) AS total_unidades,
            COALESCE(agg.costo_total_movimiento, 0.0000) AS costo_total_movimiento,
            agg.detalles_json
        FROM movimientos_base mb
        LEFT JOIN (
            SELECT
                dm.movimiento_id,
                COUNT(dm.id) AS total_items,
                SUM(dm.cantidad) AS total_unidades,
                SUM(dm.cantidad * dm.costo_unitario) AS costo_total_movimiento,
                JSON_ARRAYAGG(
                    JSON_OBJECT(
                        'detalle_id', dm.id,
                        'producto_id', p.id,
                        'sku', p.sku,
                        'producto_nombre', p.nombre,
                        'lote_id', dm.lote_id,
                        'codigo_lote', pl.codigo_lote,
                        'fecha_vencimiento', pl.fecha_vencimiento,
                        'cantidad', dm.cantidad,
                        'costo_unitario', dm.costo_unitario,
                        'descuento_unitario', dm.descuento_unitario
                    )
                ) AS detalles_json
            FROM detalle_movimiento dm
            INNER JOIN producto p ON p.id = dm.producto_id
            LEFT JOIN producto_lote pl ON pl.id = dm.lote_id
            GROUP BY dm.movimiento_id
        ) agg ON agg.movimiento_id = mb.id
    )
    SELECT
        ROW_NUMBER() OVER(
            ORDER BY
                CASE WHEN v_ordenar_por = 'FECHA_DESC' THEN ma.fecha_registro END DESC,
                CASE WHEN v_ordenar_por = 'FECHA_ASC' THEN ma.fecha_registro END ASC,
                CASE WHEN v_ordenar_por = 'TIPO_ASC' THEN ma.tipo END ASC,
                CASE WHEN v_ordenar_por = 'ESTADO_ASC' THEN ma.estado END ASC,
                ma.id DESC
        ) AS fila_nro,
        ma.id,
        ma.negocio_id,
        ma.sucursal_id,
        ma.sucursal_nombre,
        ma.almacen_origen_id,
        ma.almacen_origen_nombre,
        ma.almacen_origen_tipo,
        ma.almacen_destino_id,
        ma.almacen_destino_nombre,
        ma.almacen_destino_tipo,
        ma.proveedor_id,
        ma.proveedor_nombre,
        ma.proveedor_ruc,
        ma.usuario_id,
        ma.usuario_nombre,
        ma.usuario_correo,
        ma.tipo,
        ma.estado,
        ma.motivo,
        ma.codigo_transferencia,
        ma.movimiento_reverso_id,
        ma.fecha_registro,
        ma.fecha_aplicacion,
        ma.total_items,
        ma.total_unidades,
        ma.costo_total_movimiento,
        ma.detalles_json,
        COUNT(*) OVER() AS total_registros
    FROM movimientos_agregados ma
    ORDER BY
        CASE WHEN v_ordenar_por = 'FECHA_DESC' THEN ma.fecha_registro END DESC,
        CASE WHEN v_ordenar_por = 'FECHA_ASC' THEN ma.fecha_registro END ASC,
        CASE WHEN v_ordenar_por = 'TIPO_ASC' THEN ma.tipo END ASC,
        CASE WHEN v_ordenar_por = 'ESTADO_ASC' THEN ma.estado END ASC,
        ma.id DESC
    LIMIT v_limite OFFSET v_offset;

END sp_block$$

DELIMITER ;
