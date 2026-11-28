-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_listar_productos
-- DESCRIPCIÓN: Consulta el listado paginado de productos para el catálogo:
--   1. Valida multi-inquilino (negocio activo, producto.deleted_at IS NULL).
--   2. Sanitiza y normaliza parámetros (' ' -> NULL con NULLIF(TRIM())).
--   3. Paginación segura mediante LIMIT y OFFSET con rango acotado (1 a 500 filas).
--   4. Cálculo consolidado de stock total y disponible libre (actual - reservada),
--      filtrado por almacén específico o acumulado global del negocio.
--   5. Cruce con políticas de reposición activas (Stock de Seguridad, ROP, Stock Máximo).
--   6. Cruce con la última Clasificación ABC calculada (Clase A, B, C o SIN_CLASIFICAR).
--   7. Cálculo dinámico de Margen de Ganancia Porcentual:
--      ((precio_venta - costo_promedio) / precio_venta) * 100.
--   8. Clasificación semántica de estado de stock:
--      'AGOTADO' (<= 0), 'BAJO_STOCK' (<= stock_seguridad o ROP), 'DISPONIBLE'.
--   9. Búsqueda multicriterio (Nombre, SKU, Código de barras).
--  10. Conteo total en una sola pasada con la función de ventana COUNT(*) OVER().
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_listar_productos`;

DELIMITER $$

CREATE PROCEDURE `sp_listar_productos`(
    IN p_negocio_id CHAR(36),
    IN p_almacen_id CHAR(36),
    IN p_categoria_id CHAR(36),
    IN p_search VARCHAR(100),
    IN p_estado_stock VARCHAR(20),     -- 'TODOS', 'DISPONIBLE', 'BAJO_STOCK', 'AGOTADO'
    IN p_clase_abc VARCHAR(5),         -- 'TODOS', 'A', 'B', 'C'
    IN p_activo TINYINT(1),            -- 1 = solo activos (default), 0 = inactivos, NULL = solo activos
    IN p_ordenar_por VARCHAR(30),      -- 'NOMBRE_ASC', 'NOMBRE_DESC', 'STOCK_ASC', 'STOCK_DESC', 'PRECIO_ASC', 'PRECIO_DESC', 'MARGEN_DESC', 'RECIENTES'
    IN p_limite INT,                   -- Filas por página (clamped 1 a 500, default 10)
    IN p_offset INT                    -- Desplazamiento (default 0)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_categoria_id CHAR(36);
    DECLARE v_search VARCHAR(100);
    DECLARE v_estado_stock VARCHAR(20);
    DECLARE v_clase_abc VARCHAR(5);
    DECLARE v_activo TINYINT(1);
    DECLARE v_ordenar_por VARCHAR(30);
    DECLARE v_limite INT;
    DECLARE v_offset INT;

    DECLARE v_negocio_valido INT DEFAULT 0;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_categoria_id = NULLIF(TRIM(p_categoria_id), '');
    SET v_search = NULLIF(TRIM(p_search), '');
    SET v_estado_stock = UPPER(NULLIF(TRIM(p_estado_stock), ''));
    SET v_clase_abc = UPPER(NULLIF(TRIM(p_clase_abc), ''));
    SET v_activo = COALESCE(p_activo, 1);
    SET v_ordenar_por = UPPER(COALESCE(NULLIF(TRIM(p_ordenar_por), ''), 'NOMBRE_ASC'));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar productos';
    END IF;

    -- Validar que el negocio exista y esté activo
    SELECT COUNT(*) INTO v_negocio_valido
      FROM negocio
     WHERE id = v_negocio_id
       AND activo = 1;

    IF v_negocio_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El negocio no existe o se encuentra inactivo';
    END IF;

    -- Protección contra desbordamiento o valores negativos en límites de paginación
    SET v_limite = LEAST(GREATEST(COALESCE(p_limite, 10), 1), 500);
    SET v_offset = GREATEST(COALESCE(p_offset, 0), 0);

    -- 2. Consulta Paginada Principal con CTEs optimizadas
    WITH stock_calc AS (
        -- Stock acumulado (global o filtrado por almacén comercial activo)
        SELECT
            sa.producto_id,
            COALESCE(SUM(sa.cantidad_actual), 0) AS stock_total,
            COALESCE(SUM(GREATEST(0, sa.cantidad_actual - sa.cantidad_reservada)), 0) AS stock_disponible
        FROM stock_almacen sa
        INNER JOIN almacen a ON a.id = sa.almacen_id
        INNER JOIN sucursal s ON s.id = a.sucursal_id
        WHERE s.negocio_id = v_negocio_id
          AND a.activo = 1
          AND a.deleted_at IS NULL
          AND a.tipo <> 'MERMAS_CUARENTENA'
          AND (v_almacen_id IS NULL OR sa.almacen_id = v_almacen_id)
        GROUP BY sa.producto_id
    ),
    politica_calc AS (
        -- Política de reposición asociada
        SELECT
            pr.producto_id,
            COALESCE(MAX(pr.stock_seguridad), 0) AS stock_seguridad,
            COALESCE(MAX(pr.punto_reorden), 0) AS punto_reorden,
            COALESCE(MAX(pr.stock_maximo), 0) AS stock_maximo
        FROM politica_reposicion pr
        INNER JOIN almacen a ON a.id = pr.almacen_id
        INNER JOIN sucursal s ON s.id = a.sucursal_id
        WHERE s.negocio_id = v_negocio_id
          AND a.activo = 1
          AND a.deleted_at IS NULL
          AND (v_almacen_id IS NULL OR pr.almacen_id = v_almacen_id)
        GROUP BY pr.producto_id
    ),
    abc_calc AS (
        -- Clasificación ABC vigente
        SELECT
            abc.producto_id,
            abc.clase AS clase_abc,
            abc.valor_consumo
        FROM clasificacion_abc abc
        WHERE abc.negocio_id = v_negocio_id
    ),
    productos_enriquecidos AS (
        SELECT
            p.id,
            p.sku,
            p.codigo_barras,
            p.nombre,
            p.descripcion,
            p.categoria_id,
            COALESCE(c.nombre, 'Sin categoria') AS categoria_nombre,
            p.unidad_medida_id,
            COALESCE(um.nombre, 'Unidad') AS unidad_medida_nombre,
            COALESCE(um.simbolo, 'UND') AS unidad_medida_simbolo,
            p.maneja_lotes,
            p.activo,
            COALESCE(p.costo_promedio, 0.0000) AS costo_promedio,
            p.precio_venta_base,
            ROUND(
                CASE
                    WHEN p.precio_venta_base > 0 THEN
                        ((p.precio_venta_base - COALESCE(p.costo_promedio, 0.0000)) / p.precio_venta_base) * 100
                    ELSE 0.00
                END,
                2
            ) AS margen_ganancia_porcentaje,
            COALESCE(sc.stock_total, 0) AS stock_total,
            COALESCE(sc.stock_disponible, 0) AS stock_disponible,
            COALESCE(pol.stock_seguridad, 0) AS stock_seguridad,
            COALESCE(pol.punto_reorden, 0) AS punto_reorden,
            COALESCE(pol.stock_maximo, 0) AS stock_maximo,
            COALESCE(abc.clase_abc, 'C') AS clase_abc,
            CASE
                WHEN COALESCE(sc.stock_disponible, 0) <= 0 THEN 'AGOTADO'
                WHEN COALESCE(sc.stock_disponible, 0) <= COALESCE(pol.stock_seguridad, 0)
                     OR (COALESCE(pol.punto_reorden, 0) > 0 AND COALESCE(sc.stock_disponible, 0) <= COALESCE(pol.punto_reorden, 0)) THEN 'BAJO_STOCK'
                ELSE 'DISPONIBLE'
            END AS estado_stock,
            p.created_at
        FROM producto p
        LEFT JOIN categoria c ON c.id = p.categoria_id AND c.deleted_at IS NULL
        LEFT JOIN unidad_medida um ON um.id = p.unidad_medida_id
        LEFT JOIN stock_calc sc ON sc.producto_id = p.id
        LEFT JOIN politica_calc pol ON pol.producto_id = p.id
        LEFT JOIN abc_calc abc ON abc.producto_id = p.id
        WHERE p.negocio_id = v_negocio_id
          AND p.deleted_at IS NULL
          AND (v_activo IS NULL OR p.activo = v_activo)
          AND (v_categoria_id IS NULL OR p.categoria_id = v_categoria_id)
          AND (
              v_search IS NULL
              OR p.nombre LIKE CONCAT('%', v_search, '%')
              OR p.sku LIKE CONCAT('%', v_search, '%')
              OR p.codigo_barras LIKE CONCAT('%', v_search, '%')
          )
    ),
    productos_filtrados AS (
        SELECT pe.*
        FROM productos_enriquecidos pe
        WHERE (v_estado_stock IS NULL OR v_estado_stock = 'TODOS' OR pe.estado_stock = v_estado_stock)
          AND (v_clase_abc IS NULL OR v_clase_abc = 'TODOS' OR pe.clase_abc = v_clase_abc)
    )
    SELECT
        ROW_NUMBER() OVER(
            ORDER BY
                CASE WHEN v_ordenar_por = 'NOMBRE_ASC' THEN pf.nombre END ASC,
                CASE WHEN v_ordenar_por = 'NOMBRE_DESC' THEN pf.nombre END DESC,
                CASE WHEN v_ordenar_por = 'STOCK_ASC' THEN pf.stock_disponible END ASC,
                CASE WHEN v_ordenar_por = 'STOCK_DESC' THEN pf.stock_disponible END DESC,
                CASE WHEN v_ordenar_por = 'PRECIO_ASC' THEN pf.precio_venta_base END ASC,
                CASE WHEN v_ordenar_por = 'PRECIO_DESC' THEN pf.precio_venta_base END DESC,
                CASE WHEN v_ordenar_por = 'MARGEN_DESC' THEN pf.margen_ganancia_porcentaje END DESC,
                CASE WHEN v_ordenar_por = 'RECIENTES' THEN pf.created_at END DESC,
                pf.id ASC
        ) AS fila_nro,
        pf.id,
        pf.sku,
        pf.codigo_barras,
        pf.nombre,
        pf.descripcion,
        pf.categoria_id,
        pf.categoria_nombre,
        pf.unidad_medida_id,
        pf.unidad_medida_nombre,
        pf.unidad_medida_simbolo,
        pf.maneja_lotes,
        pf.activo,
        pf.costo_promedio,
        pf.precio_venta_base,
        pf.margen_ganancia_porcentaje,
        pf.stock_total,
        pf.stock_disponible,
        pf.stock_seguridad,
        pf.punto_reorden,
        pf.stock_maximo,
        pf.clase_abc,
        pf.estado_stock,
        COUNT(*) OVER() AS total_registros
    FROM productos_filtrados pf
    ORDER BY
        CASE WHEN v_ordenar_por = 'NOMBRE_ASC' THEN pf.nombre END ASC,
        CASE WHEN v_ordenar_por = 'NOMBRE_DESC' THEN pf.nombre END DESC,
        CASE WHEN v_ordenar_por = 'STOCK_ASC' THEN pf.stock_disponible END ASC,
        CASE WHEN v_ordenar_por = 'STOCK_DESC' THEN pf.stock_disponible END DESC,
        CASE WHEN v_ordenar_por = 'PRECIO_ASC' THEN pf.precio_venta_base END ASC,
        CASE WHEN v_ordenar_por = 'PRECIO_DESC' THEN pf.precio_venta_base END DESC,
        CASE WHEN v_ordenar_por = 'MARGEN_DESC' THEN pf.margen_ganancia_porcentaje END DESC,
        CASE WHEN v_ordenar_por = 'RECIENTES' THEN pf.created_at END DESC,
        pf.id ASC
    LIMIT v_limite OFFSET v_offset;

END sp_block$$

DELIMITER ;
