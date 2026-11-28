-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_listar_politicas_reposicion
-- DESCRIPCIÓN: Consulta el listado paginado y clasificado de políticas de reposición (ROP):
--   1. Valida multi-inquilino (negocio activo y almacén opcional).
--   2. Cruza atómicamente la política de reposición configurada con el stock
--      físico real (actual, reservado y libre disponible) en tiempo real.
--   3. Obtiene el proveedor óptimo o preferente de cada producto desde producto_proveedor.
--   4. Clasifica semánticamente el estado de reabastecimiento:
--      - SIN_STOCK  (stock_disponible <= 0)
--      - REPONER    (stock_disponible <= punto_reorden)
--      - OPTIMO     (punto_reorden < stock_disponible <= stock_maximo)
--      - SOBRESTOCK (stock_maximo > 0 AND stock_disponible > stock_maximo)
--   5. Calcula la cantidad sugerida de compra y la inversión estimada:
--      - Si está en reorden: GREATEST(0, stock_maximo - stock_disponible)
--      - Inversión = cantidad_sugerida * COALESCE(costo_compra, costo_promedio, 0)
--   6. Búsqueda multicriterio (producto, SKU, código de barras, proveedor).
--   7. Paginación segura con ROW_NUMBER y COUNT(*) OVER().
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_listar_politicas_reposicion`;

DELIMITER $$

CREATE PROCEDURE `sp_listar_politicas_reposicion`(
    IN p_negocio_id CHAR(36),
    IN p_almacen_id CHAR(36),              -- Opcional (filtra a un almacén específico)
    IN p_categoria_id CHAR(36),            -- Opcional (filtra por categoría)
    IN p_estado_reposicion VARCHAR(20),    -- 'TODOS', 'SIN_STOCK', 'REPONER', 'OPTIMO', 'SOBRESTOCK'
    IN p_search VARCHAR(100),              -- Busca en producto.nombre, sku, codigo_barras, proveedor
    IN p_ordenar_por VARCHAR(30),          -- 'URGENCIA_DESC', 'STOCK_ASC', 'STOCK_DESC', 'PRODUCTO_ASC', 'SUGERIDO_DESC', 'ALMACEN_ASC'
    IN p_limite INT,                       -- Filas por página (clamped 1 a 500, default 10)
    IN p_offset INT                        -- Desplazamiento (default 0)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_categoria_id CHAR(36);
    DECLARE v_estado_reposicion VARCHAR(20);
    DECLARE v_search VARCHAR(100);
    DECLARE v_ordenar_por VARCHAR(30);
    DECLARE v_limite INT;
    DECLARE v_offset INT;

    DECLARE v_negocio_valido INT DEFAULT 0;
    DECLARE v_almacen_valido INT DEFAULT 0;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_categoria_id = NULLIF(TRIM(p_categoria_id), '');
    SET v_estado_reposicion = UPPER(NULLIF(TRIM(p_estado_reposicion), ''));
    SET v_search = NULLIF(TRIM(p_search), '');
    SET v_ordenar_por = UPPER(COALESCE(NULLIF(TRIM(p_ordenar_por), ''), 'URGENCIA_DESC'));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar politicas de reposicion';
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

    -- Validar almacén opcional
    IF v_almacen_id IS NOT NULL THEN
        SELECT COUNT(*) INTO v_almacen_valido
          FROM almacen a
          INNER JOIN sucursal s ON s.id = a.sucursal_id
         WHERE a.id = v_almacen_id
           AND s.negocio_id = v_negocio_id
           AND a.activo = 1
           AND a.deleted_at IS NULL
           AND a.tipo <> 'MERMAS_CUARENTENA';

        IF v_almacen_valido = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'El almacen especificado no existe, esta inactivo o no pertenece al negocio';
        END IF;
    END IF;

    -- Protección de límites
    SET v_limite = LEAST(GREATEST(COALESCE(p_limite, 10), 1), 500);
    SET v_offset = GREATEST(COALESCE(p_offset, 0), 0);

    -- 2. Consulta con CTEs
    WITH prov_optimo AS (
        SELECT
            pp.producto_id,
            pp.proveedor_id,
            pr.razon_social AS proveedor_nombre,
            COALESCE(pp.lead_time_dias, pr.lead_time_promedio_dias, 3) AS lead_time,
            pp.costo_compra,
            ROW_NUMBER() OVER (
                PARTITION BY pp.producto_id
                ORDER BY
                    COALESCE(pp.es_preferente, 0) DESC,
                    COALESCE(pp.lead_time_dias, pr.lead_time_promedio_dias, 3) ASC,
                    pp.costo_compra ASC
            ) AS rn
        FROM producto_proveedor pp
        INNER JOIN proveedor pr ON pr.id = pp.proveedor_id AND pr.activo = 1 AND pr.deleted_at IS NULL
    ),
    stock_por_almacen AS (
        SELECT
            sa.almacen_id,
            sa.producto_id,
            COALESCE(SUM(sa.cantidad_actual), 0) AS stock_actual,
            COALESCE(SUM(sa.cantidad_reservada), 0) AS stock_reservado,
            COALESCE(SUM(GREATEST(0, sa.cantidad_actual - sa.cantidad_reservada)), 0) AS stock_disponible
        FROM stock_almacen sa
        INNER JOIN almacen a ON a.id = sa.almacen_id AND a.activo = 1 AND a.deleted_at IS NULL AND a.tipo <> 'MERMAS_CUARENTENA'
        GROUP BY sa.almacen_id, sa.producto_id
    ),
    politicas_base AS (
        SELECT
            pr.id,
            pr.almacen_id,
            a.nombre AS almacen_nombre,
            s.id AS sucursal_id,
            s.nombre AS sucursal_nombre,
            p.id AS producto_id,
            p.nombre AS producto_nombre,
            p.sku AS producto_sku,
            p.codigo_barras AS producto_codigo_barras,
            p.categoria_id,
            COALESCE(c.nombre, 'Sin categoria') AS categoria_nombre,
            COALESCE(um.simbolo, 'UND') AS unidad_medida_simbolo,
            COALESCE(p.costo_promedio, 0.0000) AS costo_promedio,
            COALESCE(p.precio_venta_base, 0.0000) AS precio_venta,
            COALESCE(spa.stock_actual, 0) AS stock_actual,
            COALESCE(spa.stock_reservado, 0) AS stock_reservado,
            COALESCE(spa.stock_disponible, 0) AS stock_disponible,
            COALESCE(pr.stock_seguridad, 0) AS stock_seguridad,
            COALESCE(pr.punto_reorden, 0) AS punto_reorden,
            COALESCE(pr.stock_maximo, 0) AS stock_maximo,
            pr.calculado_el,
            po.proveedor_id AS proveedor_sugerido_id,
            po.proveedor_nombre AS proveedor_sugerido_nombre,
            po.lead_time AS proveedor_lead_time_dias,
            po.costo_compra AS proveedor_costo_compra
        FROM politica_reposicion pr
        INNER JOIN producto p ON p.id = pr.producto_id AND p.negocio_id = v_negocio_id AND p.deleted_at IS NULL AND p.activo = 1
        INNER JOIN almacen a ON a.id = pr.almacen_id AND a.activo = 1 AND a.deleted_at IS NULL AND a.tipo <> 'MERMAS_CUARENTENA'
        INNER JOIN sucursal s ON s.id = a.sucursal_id AND s.negocio_id = v_negocio_id
        LEFT JOIN categoria c ON c.id = p.categoria_id AND c.deleted_at IS NULL
        LEFT JOIN unidad_medida um ON um.id = p.unidad_medida_id
        LEFT JOIN prov_optimo po ON po.producto_id = p.id AND po.rn = 1
        LEFT JOIN stock_por_almacen spa ON spa.almacen_id = pr.almacen_id AND spa.producto_id = pr.producto_id
        WHERE (v_almacen_id IS NULL OR pr.almacen_id = v_almacen_id)
          AND (v_categoria_id IS NULL OR p.categoria_id = v_categoria_id)
          AND (
              v_search IS NULL
              OR p.nombre LIKE CONCAT('%', v_search, '%')
              OR p.sku LIKE CONCAT('%', v_search, '%')
              OR p.codigo_barras LIKE CONCAT('%', v_search, '%')
              OR po.proveedor_nombre LIKE CONCAT('%', v_search, '%')
          )
    ),
    politicas_clasificadas AS (
        SELECT
            pb.*,
            -- Estado de reposición
            CASE
                WHEN pb.stock_disponible <= 0 THEN 'SIN_STOCK'
                WHEN pb.stock_disponible <= pb.punto_reorden THEN 'REPONER'
                WHEN pb.stock_maximo > 0 AND pb.stock_disponible > pb.stock_maximo THEN 'SOBRESTOCK'
                ELSE 'OPTIMO'
            END AS estado_reposicion,
            -- Cantidad sugerida de compra
            CASE
                WHEN pb.stock_disponible <= pb.punto_reorden THEN
                    GREATEST(0, CASE
                        WHEN pb.stock_maximo > 0 THEN pb.stock_maximo - pb.stock_disponible
                        WHEN pb.punto_reorden > 0 THEN pb.punto_reorden * 2
                        ELSE 10
                    END)
                ELSE 0
            END AS cantidad_sugerida,
            -- Inversión estimada
            CASE
                WHEN pb.stock_disponible <= pb.punto_reorden THEN
                    GREATEST(0, CASE
                        WHEN pb.stock_maximo > 0 THEN pb.stock_maximo - pb.stock_disponible
                        WHEN pb.punto_reorden > 0 THEN pb.punto_reorden * 2
                        ELSE 10
                    END) * COALESCE(pb.proveedor_costo_compra, pb.costo_promedio, 0.0000)
                ELSE 0.0000
            END AS inversion_estimada
        FROM politicas_base pb
    ),
    politicas_filtradas AS (
        SELECT pc.*
        FROM politicas_clasificadas pc
        WHERE (
            v_estado_reposicion IS NULL
            OR v_estado_reposicion = 'TODOS'
            OR pc.estado_reposicion = v_estado_reposicion
        )
    )
    SELECT
        ROW_NUMBER() OVER (
            ORDER BY
                CASE WHEN v_ordenar_por = 'URGENCIA_DESC' THEN
                    CASE
                        WHEN estado_reposicion = 'SIN_STOCK' THEN 1
                        WHEN estado_reposicion = 'REPONER' THEN 2
                        WHEN estado_reposicion = 'SOBRESTOCK' THEN 3
                        ELSE 4
                    END
                END ASC,
                CASE WHEN v_ordenar_por = 'URGENCIA_DESC' THEN cantidad_sugerida END DESC,
                CASE WHEN v_ordenar_por = 'STOCK_ASC' THEN stock_disponible END ASC,
                CASE WHEN v_ordenar_por = 'STOCK_DESC' THEN stock_disponible END DESC,
                CASE WHEN v_ordenar_por = 'PRODUCTO_ASC' THEN producto_nombre END ASC,
                CASE WHEN v_ordenar_por = 'SUGERIDO_DESC' THEN cantidad_sugerida END DESC,
                CASE WHEN v_ordenar_por = 'ALMACEN_ASC' THEN almacen_nombre END ASC,
                producto_nombre ASC
        ) AS fila_nro,
        id,
        almacen_id,
        almacen_nombre,
        sucursal_id,
        sucursal_nombre,
        producto_id,
        producto_nombre,
        producto_sku,
        producto_codigo_barras,
        categoria_id,
        categoria_nombre,
        unidad_medida_simbolo,
        costo_promedio,
        precio_venta,
        stock_actual,
        stock_reservado,
        stock_disponible,
        stock_seguridad,
        punto_reorden,
        stock_maximo,
        estado_reposicion,
        cantidad_sugerida,
        inversion_estimada,
        proveedor_sugerido_id,
        proveedor_sugerido_nombre,
        proveedor_lead_time_dias,
        proveedor_costo_compra,
        calculado_el,
        COUNT(*) OVER() AS total_registros
    FROM politicas_filtradas
    ORDER BY fila_nro ASC
    LIMIT v_limite
    OFFSET v_offset;

END sp_block $$

DELIMITER ;
