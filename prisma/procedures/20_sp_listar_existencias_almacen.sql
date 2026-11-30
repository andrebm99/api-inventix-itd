-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_listar_existencias_almacen
-- DESCRIPCIÓN: Consulta el listado paginado y multicriterio de existencias
-- físicas y lotes dentro de un almacén específico:
--   1. Valida multi-inquilino (negocio_id activo, almacén existente y activo).
--   2. Sanitiza y normaliza parámetros (' ' -> NULL con NULLIF(TRIM())).
--   3. Obtiene existencias físicas (stock_almacen) con detalle de lote y producto.
--   4. Búsqueda multicriterio (código de lote, nombre de producto, SKU, código de existencia, código de barras).
--   5. Filtro opcional por estado de stock: 'TODOS', 'CON_STOCK', 'SIN_STOCK', 'POR_VENCER', 'VENCIDO'.
--   6. Ordenamiento determinista (PRODUCTO_ASC, STOCK_DESC, FEFO_ASC, FECHA_VENCIMIENTO_ASC, SKU_ASC).
--   7. Paginación server-side con ROW_NUMBER y COUNT(*) OVER().
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_listar_existencias_almacen`;

DELIMITER $$

CREATE PROCEDURE `sp_listar_existencias_almacen`(
    IN p_negocio_id CHAR(36),
    IN p_almacen_id CHAR(36),          -- Requerido: almacén objetivo
    IN p_search VARCHAR(100),          -- Opcional: busca en producto.nombre, sku, codigo_barras, codigo_existencia, codigo_lote
    IN p_estado VARCHAR(20),           -- Opcional: 'TODOS', 'CON_STOCK', 'SIN_STOCK', 'POR_VENCER', 'VENCIDO'
    IN p_ordenar_por VARCHAR(30),      -- 'PRODUCTO_ASC', 'STOCK_DESC', 'FEFO_ASC', 'FECHA_VENCIMIENTO_ASC', 'SKU_ASC'
    IN p_limite INT,                   -- Filas por página (clamped 1 a 500, default 10)
    IN p_offset INT                    -- Desplazamiento (default 0)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_search VARCHAR(100);
    DECLARE v_estado VARCHAR(20);
    DECLARE v_ordenar_por VARCHAR(30);
    DECLARE v_limite INT;
    DECLARE v_offset INT;

    DECLARE v_negocio_valido INT DEFAULT 0;
    DECLARE v_almacen_valido INT DEFAULT 0;
    DECLARE v_dias_alerta INT DEFAULT 30;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_search = NULLIF(TRIM(p_search), '');
    SET v_estado = UPPER(COALESCE(NULLIF(TRIM(p_estado), ''), 'TODOS'));
    SET v_ordenar_por = UPPER(COALESCE(NULLIF(TRIM(p_ordenar_por), ''), 'PRODUCTO_ASC'));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar las existencias del almacen';
    END IF;

    IF v_almacen_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El ID del almacen es requerido para consultar sus existencias';
    END IF;

    -- Validar que el negocio exista y esté activo
    SELECT COUNT(*) INTO v_negocio_valido
      FROM negocio
     WHERE id = v_negocio_id
       AND activo = 1;

    IF v_negocio_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El negocio no existe o se encuentra inactivo';
    END IF;

    -- Validar almacén perteneciente al negocio
    SELECT COUNT(*) INTO v_almacen_valido
      FROM almacen a
      JOIN sucursal s ON s.id = a.sucursal_id
     WHERE a.id = v_almacen_id
       AND s.negocio_id = v_negocio_id
       AND a.deleted_at IS NULL;

    IF v_almacen_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El almacen especificado no existe o no pertenece a este negocio';
    END IF;

    -- Obtener días de alerta de vencimiento
    SELECT COALESCE(dias_alerta_vencimiento, 30) INTO v_dias_alerta
      FROM configuracion_negocio
     WHERE negocio_id = v_negocio_id
     LIMIT 1;

    -- Clamping de paginación
    SET v_limite = LEAST(500, GREATEST(1, COALESCE(p_limite, 10)));
    SET v_offset = GREATEST(0, COALESCE(p_offset, 0));

    -- Consulta Paginada
    WITH stock_base AS (
        SELECT
            sa.id AS stock_id,
            sa.almacen_id,
            a.nombre AS almacen_nombre,
            a.tipo AS almacen_tipo,
            p.id AS producto_id,
            p.nombre AS producto_nombre,
            p.sku AS producto_sku,
            p.codigo_barras AS producto_codigo_barras,
            COALESCE(c.nombre, 'Sin categoría') AS categoria_nombre,
            COALESCE(um.simbolo, 'UND') AS unidad_medida_simbolo,
            COALESCE(p.costo_promedio, 0.0000) AS costo_promedio,
            COALESCE(p.precio_venta_base, 0.00) AS precio_venta,
            sa.codigo_existencia,
            COALESCE(sa.cantidad_actual, 0) AS cantidad_actual,
            COALESCE(sa.cantidad_reservada, 0) AS cantidad_reservada,
            COALESCE(GREATEST(0, sa.cantidad_actual - sa.cantidad_reservada), 0) AS cantidad_disponible,
            sa.lote_id,
            pl.codigo_lote,
            pl.fecha_fabricacion,
            pl.fecha_vencimiento,
            CASE
                WHEN pl.fecha_vencimiento IS NOT NULL THEN DATEDIFF(pl.fecha_vencimiento, CURRENT_DATE())
                ELSE NULL
            END AS dias_restantes,
            CASE
                WHEN pl.id IS NOT NULL AND pl.fecha_vencimiento < CURRENT_DATE() THEN 'VENCIDO'
                WHEN pl.id IS NOT NULL AND DATEDIFF(pl.fecha_vencimiento, CURRENT_DATE()) <= v_dias_alerta THEN 'POR_VENCER'
                WHEN pl.id IS NOT NULL AND pl.estado = 'CUARENTENA' THEN 'CUARENTENA'
                WHEN sa.cantidad_actual <= 0 THEN 'SIN_STOCK'
                ELSE 'DISPONIBLE'
            END AS estado_existencia
        FROM stock_almacen sa
        INNER JOIN almacen a ON a.id = sa.almacen_id
        INNER JOIN producto p ON p.id = sa.producto_id AND p.negocio_id = v_negocio_id AND p.deleted_at IS NULL
        LEFT JOIN categoria c ON c.id = p.categoria_id AND c.deleted_at IS NULL
        LEFT JOIN unidad_medida um ON um.id = p.unidad_medida_id
        LEFT JOIN producto_lote pl ON pl.id = sa.lote_id
        WHERE sa.almacen_id = v_almacen_id
          AND (
              v_search IS NULL
              OR p.nombre LIKE CONCAT('%', v_search, '%')
              OR p.sku LIKE CONCAT('%', v_search, '%')
              OR p.codigo_barras LIKE CONCAT('%', v_search, '%')
              OR sa.codigo_existencia LIKE CONCAT('%', v_search, '%')
              OR (pl.codigo_lote IS NOT NULL AND pl.codigo_lote LIKE CONCAT('%', v_search, '%'))
          )
    ),
    stock_filtrado AS (
        SELECT
            sb.*,
            COUNT(*) OVER() AS total_registros,
            ROW_NUMBER() OVER(
                ORDER BY
                    CASE WHEN v_ordenar_por = 'PRODUCTO_ASC' THEN sb.producto_nombre END ASC,
                    CASE WHEN v_ordenar_por = 'STOCK_DESC' THEN sb.cantidad_disponible END DESC,
                    CASE WHEN v_ordenar_por = 'STOCK_ASC' THEN sb.cantidad_disponible END ASC,
                    CASE WHEN v_ordenar_por = 'SKU_ASC' THEN sb.producto_sku END ASC,
                    CASE WHEN v_ordenar_por IN ('FEFO_ASC', 'FECHA_VENCIMIENTO_ASC') THEN sb.fecha_vencimiento END ASC,
                    sb.producto_nombre ASC,
                    sb.stock_id ASC
            ) AS fila_nro
        FROM stock_base sb
        WHERE (
            v_estado = 'TODOS'
            OR (v_estado = 'CON_STOCK' AND sb.cantidad_disponible > 0)
            OR (v_estado = 'SIN_STOCK' AND sb.cantidad_disponible <= 0)
            OR (v_estado = 'POR_VENCER' AND sb.estado_existencia = 'POR_VENCER')
            OR (v_estado = 'VENCIDO' AND sb.estado_existencia = 'VENCIDO')
        )
    )
    SELECT
        fila_nro,
        stock_id,
        almacen_id,
        almacen_nombre,
        almacen_tipo,
        producto_id,
        producto_nombre,
        producto_sku,
        producto_codigo_barras,
        categoria_nombre,
        unidad_medida_simbolo,
        costo_promedio,
        precio_venta,
        codigo_existencia,
        cantidad_actual,
        cantidad_reservada,
        cantidad_disponible,
        lote_id,
        codigo_lote,
        fecha_fabricacion,
        fecha_vencimiento,
        dias_restantes,
        estado_existencia,
        total_registros
    FROM stock_filtrado
    ORDER BY fila_nro ASC
    LIMIT v_limite OFFSET v_offset;

END sp_block $$

DELIMITER ;
