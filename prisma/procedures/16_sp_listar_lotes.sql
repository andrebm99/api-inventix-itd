-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_listar_lotes
-- DESCRIPCIÓN: Consulta el listado paginado y clasificado de lotes y vencimientos (FEFO):
--   1. Valida multi-inquilino (negocio_id activo, producto.deleted_at IS NULL).
--   2. Sanitiza y normaliza parámetros (' ' -> NULL con NULLIF(TRIM())).
--   3. Obtiene la política de días de alerta de vencimiento desde configuracion_negocio (default 30 días).
--   4. Calcula existencias en tiempo real (actual, reservada y disponible libre):
--      - Si se especifica p_almacen_id: filtra a ese almacén específico.
--      - Si es NULL o 'TODOS': consolida existencias de todos los almacenes comerciales del negocio.
--   5. Clasificación FEFO y cálculo dinámico de días restantes:
--      - DATEDIFF(fecha_vencimiento, CURRENT_DATE()) AS dias_restantes
--      - VENCIDO (dias_restantes < 0)
--      - POR_VENCER (0 <= dias_restantes <= dias_alerta)
--      - CUARENTENA (pl.estado = 'CUARENTENA')
--      - AGOTADO (stock_disponible <= 0)
--      - DISPONIBLE (Vigente con stock)
--   6. Búsqueda multicriterio (código de lote, nombre de producto, SKU, código de barras).
--   7. Filtro por estado calculado o sanitario (TODOS, DISPONIBLE, POR_VENCER, VENCIDO, CUARENTENA, AGOTADO).
--   8. Ordenamiento determinista (FEFO: FECHA_VENCIMIENTO_ASC por defecto).
--   9. Correlativo ordinal continuo (ROW_NUMBER) y total_registros (COUNT(*) OVER).
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_listar_lotes`;

DELIMITER $$

CREATE PROCEDURE `sp_listar_lotes`(
    IN p_negocio_id CHAR(36),
    IN p_almacen_id CHAR(36),          -- Opcional (filtra a un almacén específico)
    IN p_producto_id CHAR(36),         -- Opcional (filtra a un producto específico)
    IN p_estado VARCHAR(20),           -- Opcional: 'TODOS', 'DISPONIBLE', 'POR_VENCER', 'VENCIDO', 'CUARENTENA', 'AGOTADO'
    IN p_search VARCHAR(100),          -- Opcional: busca en codigo_lote, producto.nombre, sku, codigo_barras
    IN p_ordenar_por VARCHAR(30),      -- 'FEFO_ASC' / 'FECHA_VENCIMIENTO_ASC', 'FECHA_VENCIMIENTO_DESC', 'STOCK_DESC', 'STOCK_ASC', 'PRODUCTO_ASC', 'LOTE_ASC'
    IN p_limite INT,                   -- Filas por página (clamped 1 a 500, default 10)
    IN p_offset INT                    -- Desplazamiento (default 0)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_producto_id CHAR(36);
    DECLARE v_estado VARCHAR(20);
    DECLARE v_search VARCHAR(100);
    DECLARE v_ordenar_por VARCHAR(30);
    DECLARE v_limite INT;
    DECLARE v_offset INT;

    DECLARE v_negocio_valido INT DEFAULT 0;
    DECLARE v_dias_alerta INT DEFAULT 30;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_producto_id = NULLIF(TRIM(p_producto_id), '');
    SET v_estado = UPPER(NULLIF(TRIM(p_estado), ''));
    SET v_search = NULLIF(TRIM(p_search), '');
    SET v_ordenar_por = UPPER(COALESCE(NULLIF(TRIM(p_ordenar_por), ''), 'FECHA_VENCIMIENTO_ASC'));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar lotes';
    END IF;

    -- Validar que el negocio exista y esté activo
    SELECT COUNT(*) INTO v_negocio_valido
      FROM negocio
     WHERE id = v_negocio_id
       AND activo = 1;

    IF v_negocio_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El negocio no existe o se encuentra inactivo';
    END IF;

    -- Obtener días de alerta configurados para el negocio
    SELECT COALESCE(dias_alerta_vencimiento, 30)
      INTO v_dias_alerta
      FROM configuracion_negocio
     WHERE negocio_id = v_negocio_id;

    IF v_dias_alerta IS NULL OR v_dias_alerta <= 0 THEN
        SET v_dias_alerta = 30;
    END IF;

    -- Protección contra desbordamiento o valores negativos en paginación
    SET v_limite = LEAST(GREATEST(COALESCE(p_limite, 10), 1), 500);
    SET v_offset = GREATEST(COALESCE(p_offset, 0), 0);

    -- 2. Consulta Paginada con CTEs
    WITH lotes_base AS (
        SELECT
            pl.id,
            pl.producto_id,
            p.nombre AS producto_nombre,
            p.sku AS producto_sku,
            p.codigo_barras AS producto_codigo_barras,
            c.nombre AS categoria_nombre,
            COALESCE(um.simbolo, 'UND') AS unidad_medida_simbolo,
            pl.codigo_lote,
            pl.fecha_fabricacion,
            pl.fecha_vencimiento,
            DATEDIFF(pl.fecha_vencimiento, CURRENT_DATE()) AS dias_restantes,
            COALESCE(p.costo_promedio, 0.0000) AS costo_unitario,
            p.precio_venta_base AS precio_venta,
            pl.estado AS estado_sanitario,
            COALESCE(SUM(sa.cantidad_actual), 0) AS cantidad_actual,
            COALESCE(SUM(sa.cantidad_reservada), 0) AS cantidad_reservada,
            COALESCE(SUM(GREATEST(0, sa.cantidad_actual - sa.cantidad_reservada)), 0) AS cantidad_disponible,
            COUNT(DISTINCT a.id) AS total_almacenes,
            MAX(a.id) AS primer_almacen_id,
            MAX(a.nombre) AS primer_almacen_nombre,
            JSON_ARRAYAGG(
                JSON_OBJECT(
                    'almacen_id', a.id,
                    'almacen_nombre', a.nombre,
                    'cantidad_actual', COALESCE(sa.cantidad_actual, 0),
                    'cantidad_disponible', COALESCE(GREATEST(0, sa.cantidad_actual - sa.cantidad_reservada), 0)
                )
            ) AS almacenes_detalle_json
        FROM producto_lote pl
        INNER JOIN producto p ON p.id = pl.producto_id
        LEFT JOIN categoria c ON c.id = p.categoria_id AND c.deleted_at IS NULL
        LEFT JOIN unidad_medida um ON um.id = p.unidad_medida_id
        LEFT JOIN stock_almacen sa ON sa.lote_id = pl.id
        LEFT JOIN almacen a ON a.id = sa.almacen_id AND a.activo = 1 AND a.deleted_at IS NULL AND a.tipo <> 'MERMAS_CUARENTENA'
        WHERE p.negocio_id = v_negocio_id
          AND p.deleted_at IS NULL
          AND (v_producto_id IS NULL OR pl.producto_id = v_producto_id)
          AND (
              v_almacen_id IS NULL
              OR sa.almacen_id = v_almacen_id
          )
          AND (
              v_search IS NULL
              OR pl.codigo_lote LIKE CONCAT('%', v_search, '%')
              OR p.nombre LIKE CONCAT('%', v_search, '%')
              OR p.sku LIKE CONCAT('%', v_search, '%')
              OR p.codigo_barras LIKE CONCAT('%', v_search, '%')
          )
        GROUP BY
            pl.id,
            pl.producto_id,
            p.nombre,
            p.sku,
            p.codigo_barras,
            c.nombre,
            um.simbolo,
            pl.codigo_lote,
            pl.fecha_fabricacion,
            pl.fecha_vencimiento,
            p.costo_promedio,
            p.precio_venta_base,
            pl.estado
        HAVING (
            v_almacen_id IS NULL
            OR cantidad_actual > 0
            OR cantidad_disponible > 0
        )
    ),
    lotes_clasificados AS (
        SELECT
            lb.*,
            CASE
                WHEN lb.estado_sanitario = 'CUARENTENA' THEN 'CUARENTENA'
                WHEN lb.dias_restantes < 0 THEN 'VENCIDO'
                WHEN lb.dias_restantes <= v_dias_alerta THEN 'POR_VENCER'
                WHEN lb.cantidad_disponible <= 0 THEN 'AGOTADO'
                ELSE 'DISPONIBLE'
            END AS estado_calculado,
            CASE
                WHEN v_almacen_id IS NOT NULL THEN lb.primer_almacen_nombre
                WHEN lb.total_almacenes > 1 THEN 'Multiples almacenes'
                WHEN lb.total_almacenes = 1 THEN lb.primer_almacen_nombre
                ELSE 'Sin existencias'
            END AS almacen_resumen_nombre
        FROM lotes_base lb
    ),
    lotes_filtrados AS (
        SELECT lc.*
        FROM lotes_clasificados lc
        WHERE (
            v_estado IS NULL
            OR v_estado = 'TODOS'
            OR lc.estado_calculado = v_estado
            OR lc.estado_sanitario = v_estado
        )
    )
    SELECT
        ROW_NUMBER() OVER(
            ORDER BY
                CASE WHEN v_ordenar_por IN ('FEFO_ASC', 'FECHA_VENCIMIENTO_ASC') THEN lf.fecha_vencimiento END ASC,
                CASE WHEN v_ordenar_por = 'FECHA_VENCIMIENTO_DESC' THEN lf.fecha_vencimiento END DESC,
                CASE WHEN v_ordenar_por = 'STOCK_DESC' THEN lf.cantidad_disponible END DESC,
                CASE WHEN v_ordenar_por = 'STOCK_ASC' THEN lf.cantidad_disponible END ASC,
                CASE WHEN v_ordenar_por = 'PRODUCTO_ASC' THEN lf.producto_nombre END ASC,
                CASE WHEN v_ordenar_por = 'LOTE_ASC' THEN lf.codigo_lote END ASC,
                lf.id ASC
        ) AS fila_nro,
        lf.id,
        lf.producto_id,
        lf.producto_nombre,
        lf.producto_sku,
        lf.producto_codigo_barras,
        lf.categoria_nombre,
        lf.unidad_medida_simbolo,
        lf.codigo_lote,
        lf.fecha_fabricacion,
        lf.fecha_vencimiento,
        lf.dias_restantes,
        lf.costo_unitario,
        lf.precio_venta,
        lf.cantidad_actual,
        lf.cantidad_reservada,
        lf.cantidad_disponible,
        lf.estado_sanitario,
        lf.estado_calculado,
        lf.almacen_resumen_nombre,
        lf.almacenes_detalle_json,
        COUNT(*) OVER() AS total_registros
    FROM lotes_filtrados lf
    ORDER BY
        CASE WHEN v_ordenar_por IN ('FEFO_ASC', 'FECHA_VENCIMIENTO_ASC') THEN lf.fecha_vencimiento END ASC,
        CASE WHEN v_ordenar_por = 'FECHA_VENCIMIENTO_DESC' THEN lf.fecha_vencimiento END DESC,
        CASE WHEN v_ordenar_por = 'STOCK_DESC' THEN lf.cantidad_disponible END DESC,
        CASE WHEN v_ordenar_por = 'STOCK_ASC' THEN lf.cantidad_disponible END ASC,
        CASE WHEN v_ordenar_por = 'PRODUCTO_ASC' THEN lf.producto_nombre END ASC,
        CASE WHEN v_ordenar_por = 'LOTE_ASC' THEN lf.codigo_lote END ASC,
        lf.id ASC
    LIMIT v_limite OFFSET v_offset;

END sp_block$$

DELIMITER ;
