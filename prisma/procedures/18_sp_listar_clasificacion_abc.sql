-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_listar_clasificacion_abc
-- DESCRIPCIÓN: Consulta el listado paginado y clasificado del análisis ABC (Pareto):
--   1. Valida multi-inquilino (negocio_id activo y no eliminado).
--   2. Sanitiza y normaliza parámetros de consulta y paginación.
--   3. Filtra la última corrida calculada (MAX calculado_el) para blindaje histórico.
--   4. Cruza con el catálogo maestro (producto, categoría, unidad de medida, existencias).
--   5. Calcula la curva de Pareto matemáticamente exacta (% acumulado sobre valor_consumo).
--   6. Incluye métricas consolidadas del lote analizado (gran_total_consumo, total_clase_a,
--      total_clase_b, total_clase_c) mediante funciones de ventana analíticas.
--   7. Filtros por Clase (A, B, C o TODOS), Categoría y búsqueda textual.
--   8. Paginación segura con LIMIT y OFFSET, devolviendo total_registros con COUNT(*) OVER().
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_listar_clasificacion_abc`;

DELIMITER $$

CREATE PROCEDURE `sp_listar_clasificacion_abc`(
    IN p_negocio_id CHAR(36),
    IN p_clase VARCHAR(5),                 -- 'TODOS', 'A', 'B', 'C'
    IN p_categoria_id CHAR(36),            -- Opcional (filtro por categoría)
    IN p_search VARCHAR(100),              -- Busca en producto.nombre, sku, codigo_barras
    IN p_ordenar_por VARCHAR(30),          -- 'VALOR_DESC', 'VALOR_ASC', 'PARTICIPACION_DESC', 'PRODUCTO_ASC', 'CLASE_ASC'
    IN p_limite INT,                       -- Filas por página (clamped 1 a 500, default 10)
    IN p_offset INT                        -- Desplazamiento (default 0)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_clase VARCHAR(5);
    DECLARE v_categoria_id CHAR(36);
    DECLARE v_search VARCHAR(100);
    DECLARE v_ordenar_por VARCHAR(30);
    DECLARE v_limite INT;
    DECLARE v_offset INT;

    DECLARE v_negocio_valido INT DEFAULT 0;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_clase = UPPER(NULLIF(TRIM(p_clase), ''));
    SET v_categoria_id = NULLIF(TRIM(p_categoria_id), '');
    SET v_search = NULLIF(TRIM(p_search), '');
    SET v_ordenar_por = UPPER(COALESCE(NULLIF(TRIM(p_ordenar_por), ''), 'VALOR_DESC'));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar la clasificacion ABC';
    END IF;

    -- Validar que el negocio exista, esté activo y no esté marcado como eliminado
    SELECT COUNT(*) INTO v_negocio_valido
      FROM negocio
     WHERE id = v_negocio_id
       AND activo = 1
       AND deleted_at IS NULL;

    IF v_negocio_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El negocio no existe, se encuentra inactivo o ha sido eliminado';
    END IF;

    -- Protección contra desbordamiento o valores negativos en paginación
    SET v_limite = LEAST(GREATEST(COALESCE(p_limite, 10), 1), 500);
    SET v_offset = GREATEST(COALESCE(p_offset, 0), 0);

    -- 2. Consulta Analítica con CTEs
    WITH stock_acumulado AS (
        SELECT
            sa.producto_id,
            COALESCE(SUM(sa.cantidad_actual), 0) AS stock_total,
            COALESCE(SUM(GREATEST(0, sa.cantidad_actual - sa.cantidad_reservada)), 0) AS stock_disponible
        FROM stock_almacen sa
        INNER JOIN almacen a ON a.id = sa.almacen_id AND a.activo = 1 AND a.deleted_at IS NULL AND a.tipo <> 'MERMAS_CUARENTENA'
        INNER JOIN sucursal s ON s.id = a.sucursal_id AND s.negocio_id = v_negocio_id
        GROUP BY sa.producto_id
    ),
    ultima_corrida AS (
        SELECT MAX(ca2.calculado_el) AS max_calculado_el
        FROM clasificacion_abc ca2
        WHERE ca2.negocio_id = v_negocio_id
    ),
    abc_con_curva AS (
        SELECT
            ca.id,
            ca.negocio_id,
            ca.producto_id,
            p.nombre AS producto_nombre,
            p.sku AS producto_sku,
            p.codigo_barras AS producto_codigo_barras,
            p.categoria_id,
            COALESCE(c.nombre, 'Sin categoria') AS categoria_nombre,
            COALESCE(um.simbolo, 'UND') AS unidad_medida_simbolo,
            COALESCE(p.costo_promedio, 0.0000) AS costo_promedio,
            COALESCE(p.precio_venta_base, 0.0000) AS precio_venta,
            COALESCE(sa.stock_total, 0) AS stock_total,
            COALESCE(sa.stock_disponible, 0) AS stock_disponible,
            ca.clase,
            ca.valor_consumo,
            ca.porcentaje_participacion,
            -- Cálculo de porcentaje acumulado de Pareto sobre valor_consumo directo (sin arrastre de redondeo)
            ROUND(
                100.00 * SUM(ca.valor_consumo) OVER (
                    ORDER BY ca.valor_consumo DESC, p.nombre ASC
                ) / NULLIF(SUM(ca.valor_consumo) OVER(), 0),
                2
            ) AS porcentaje_acumulado,
            -- Métricas consolidadas del lote total analizado
            SUM(ca.valor_consumo) OVER() AS gran_total_consumo,
            SUM(CASE WHEN ca.clase = 'A' THEN 1 ELSE 0 END) OVER() AS total_clase_a,
            SUM(CASE WHEN ca.clase = 'B' THEN 1 ELSE 0 END) OVER() AS total_clase_b,
            SUM(CASE WHEN ca.clase = 'C' THEN 1 ELSE 0 END) OVER() AS total_clase_c,
            ca.periodo_inicio,
            ca.periodo_fin,
            ca.calculado_el
        FROM clasificacion_abc ca
        CROSS JOIN ultima_corrida uc
        INNER JOIN producto p ON p.id = ca.producto_id AND p.deleted_at IS NULL
        LEFT JOIN categoria c ON c.id = p.categoria_id AND c.deleted_at IS NULL
        LEFT JOIN unidad_medida um ON um.id = p.unidad_medida_id
        LEFT JOIN stock_acumulado sa ON sa.producto_id = ca.producto_id
        WHERE ca.negocio_id = v_negocio_id
          AND (uc.max_calculado_el IS NULL OR ca.calculado_el = uc.max_calculado_el)
    ),
    abc_filtrado AS (
        SELECT ac.*
        FROM abc_con_curva ac
        WHERE (v_clase IS NULL OR v_clase = 'TODOS' OR ac.clase = v_clase)
          AND (v_categoria_id IS NULL OR ac.categoria_id = v_categoria_id)
          AND (
              v_search IS NULL
              OR ac.producto_nombre LIKE CONCAT('%', v_search, '%')
              OR ac.producto_sku LIKE CONCAT('%', v_search, '%')
              OR ac.producto_codigo_barras LIKE CONCAT('%', v_search, '%')
          )
    )
    SELECT
        ROW_NUMBER() OVER (
            ORDER BY
                CASE WHEN v_ordenar_por = 'VALOR_DESC' THEN valor_consumo END DESC,
                CASE WHEN v_ordenar_por = 'VALOR_ASC' THEN valor_consumo END ASC,
                CASE WHEN v_ordenar_por = 'PARTICIPACION_DESC' THEN porcentaje_participacion END DESC,
                CASE WHEN v_ordenar_por = 'PRODUCTO_ASC' THEN producto_nombre END ASC,
                CASE WHEN v_ordenar_por = 'CLASE_ASC' THEN clase END ASC,
                valor_consumo DESC,
                producto_nombre ASC
        ) AS fila_nro,
        id,
        producto_id,
        producto_nombre,
        producto_sku,
        producto_codigo_barras,
        categoria_id,
        categoria_nombre,
        unidad_medida_simbolo,
        costo_promedio,
        precio_venta,
        stock_total,
        stock_disponible,
        clase,
        valor_consumo,
        porcentaje_participacion,
        porcentaje_acumulado,
        gran_total_consumo,
        total_clase_a,
        total_clase_b,
        total_clase_c,
        periodo_inicio,
        periodo_fin,
        calculado_el,
        COUNT(*) OVER() AS total_registros
    FROM abc_filtrado
    ORDER BY fila_nro ASC
    LIMIT v_limite
    OFFSET v_offset;

END sp_block $$

DELIMITER ;
