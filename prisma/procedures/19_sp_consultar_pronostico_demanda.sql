-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_consultar_pronostico_demanda
-- DESCRIPCIÓN: Proyecta la demanda futura de inventario a partir del historial real:
--   1. Valida multi-inquilino (negocio_id activo y deleted_at IS NULL).
--   2. Clamping dinámico de parámetros:
--      - Horizonte de proyección: 7 a 180 días (típicamente 30, 60, 90 días, default 30).
--      - Ventana histórica de ventas: 14 a 365 días (default 60).
--   3. Calcula para cada producto:
--      - Unidades vendidas en la ventana histórica y días activos con venta.
--      - Demanda diaria promedio (d = ventas_historicas / ventana_historica_dias).
--      - Demanda proyectada para el horizonte seleccionado (d * H).
--      - Stock libre disponible actual en almacenes comerciales (excluye mermas/cuarentena).
--      - Días de cobertura antes del agotamiento (Stock / d, o 999 si no hay rotación).
--      - Fecha estimada de quiebre (Stockout Date).
--      - Déficit proyectado en el horizonte e inversión monetaria preventiva requerida.
--      - Nivel de confianza estadística del modelo (ALTA, MEDIA, BAJA).
--      - Serie temporal de ventas de las últimas 8 semanas (serie_historica_json, fijo 56 días para dashboards).
--      - Cruce con recomendaciones IA recientes/pendientes (Human-in-the-Loop).
--   4. Métricas consolidadas en ventana analítica (productos en riesgo, déficit total, inversión total).
--   5. Paginación segura con ROW_NUMBER y COUNT(*) OVER().
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_consultar_pronostico_demanda`;

DELIMITER $$

CREATE PROCEDURE `sp_consultar_pronostico_demanda`(
    IN p_negocio_id CHAR(36),
    IN p_producto_id CHAR(36),             -- Opcional (filtra a un producto específico)
    IN p_horizonte_dias INT,               -- Horizonte de proyección: 7 a 180 días (default 30)
    IN p_ventana_historica_dias INT,       -- Ventana de ventas histórica analizada: 14 a 365 días (default 60)
    IN p_categoria_id CHAR(36),            -- Opcional (filtro por categoría)
    IN p_riesgo_quiebre VARCHAR(20),       -- 'TODOS', 'QUIEBRE_INMINENTE', 'SIN_STOCK', 'CUBIERTO'
    IN p_search VARCHAR(100),              -- Busca en producto.nombre, sku, codigo_barras
    IN p_ordenar_por VARCHAR(30),          -- 'QUIEBRE_ASC', 'DEMANDA_DESC', 'DEFICIT_DESC', 'PRODUCTO_ASC', 'COBERTURA_ASC'
    IN p_limite INT,                       -- Filas por página (clamped 1 a 500, default 10)
    IN p_offset INT                        -- Desplazamiento (default 0)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_producto_id CHAR(36);
    DECLARE v_horizonte_dias INT;
    DECLARE v_ventana_historica_dias INT;
    DECLARE v_categoria_id CHAR(36);
    DECLARE v_riesgo_quiebre VARCHAR(20);
    DECLARE v_search VARCHAR(100);
    DECLARE v_ordenar_por VARCHAR(30);
    DECLARE v_limite INT;
    DECLARE v_offset INT;

    DECLARE v_negocio_valido INT DEFAULT 0;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_producto_id = NULLIF(TRIM(p_producto_id), '');
    SET v_horizonte_dias = LEAST(GREATEST(COALESCE(p_horizonte_dias, 30), 7), 180);
    SET v_ventana_historica_dias = LEAST(GREATEST(COALESCE(p_ventana_historica_dias, 60), 14), 365);
    SET v_categoria_id = NULLIF(TRIM(p_categoria_id), '');
    SET v_riesgo_quiebre = UPPER(NULLIF(TRIM(p_riesgo_quiebre), ''));
    SET v_search = NULLIF(TRIM(p_search), '');
    SET v_ordenar_por = UPPER(COALESCE(NULLIF(TRIM(p_ordenar_por), ''), 'QUIEBRE_ASC'));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar pronosticos de demanda';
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

    -- Protección contra desbordamiento o valores negativos en límites de paginación
    SET v_limite = LEAST(GREATEST(COALESCE(p_limite, 10), 1), 500);
    SET v_offset = GREATEST(COALESCE(p_offset, 0), 0);

    -- 2. CTEs Analíticas de Pronóstico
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
    ventas_historicas AS (
        SELECT
            dm.producto_id,
            COALESCE(SUM(dm.cantidad), 0) AS unidades_vendidas_historicas,
            COUNT(DISTINCT DATE(m.fecha_aplicacion)) AS dias_con_ventas
        FROM movimiento m
        INNER JOIN detalle_movimiento dm ON dm.movimiento_id = m.id
        WHERE m.negocio_id = v_negocio_id
          AND m.tipo = 'SALIDA_VENTA'
          AND m.estado = 'COMPLETADO'
          AND m.fecha_aplicacion >= DATE_SUB(CURRENT_DATE(), INTERVAL v_ventana_historica_dias DAY)
        GROUP BY dm.producto_id
    ),
    ventas_por_semana AS (
        SELECT
            dm.producto_id,
            FLOOR(DATEDIFF(CURRENT_DATE(), DATE(m.fecha_aplicacion)) / 7) AS semanas_atras,
            SUM(dm.cantidad) AS unidades_semana
        FROM movimiento m
        INNER JOIN detalle_movimiento dm ON dm.movimiento_id = m.id
        WHERE m.negocio_id = v_negocio_id
          AND m.tipo = 'SALIDA_VENTA'
          AND m.estado = 'COMPLETADO'
          AND m.fecha_aplicacion >= DATE_SUB(CURRENT_DATE(), INTERVAL 56 DAY) -- Últimas 8 semanas
        GROUP BY dm.producto_id, FLOOR(DATEDIFF(CURRENT_DATE(), DATE(m.fecha_aplicacion)) / 7)
    ),
    serie_semanal AS (
        SELECT
            producto_id,
            JSON_ARRAYAGG(
                JSON_OBJECT(
                    'semana_atras', semanas_atras,
                    'etiqueta', CONCAT('Semana -', semanas_atras),
                    'unidades', unidades_semana
                )
            ) AS serie_historica_json
        FROM (
            SELECT producto_id, semanas_atras, unidades_semana
            FROM ventas_por_semana
            ORDER BY semanas_atras DESC
        ) sub_sem
        GROUP BY producto_id
    ),
    prov_optimo AS (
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
        INNER JOIN producto p ON p.id = pp.producto_id 
                             AND p.negocio_id = v_negocio_id 
                             AND p.activo = 1 
                             AND p.deleted_at IS NULL
                             AND (v_producto_id IS NULL OR p.id = v_producto_id)
        INNER JOIN proveedor pr ON pr.id = pp.proveedor_id 
                               AND pr.negocio_id = v_negocio_id
                               AND pr.activo = 1 
                               AND pr.deleted_at IS NULL
    ),
    recomendacion_reciente AS (
        SELECT
            r.producto_id,
            r.id AS recomendacion_id,
            r.estado AS recomendacion_estado,
            r.cantidad_sugerida_comprar,
            r.confianza_modelo,
            r.motivo_explicacion,
            ROW_NUMBER() OVER (
                PARTITION BY r.producto_id
                ORDER BY
                    CASE WHEN r.estado = 'PENDIENTE' THEN 1 ELSE 2 END ASC,
                    r.fecha_generacion DESC
            ) AS rn
        FROM recomendacion_reposicion_ia r
        WHERE r.negocio_id = v_negocio_id
          AND (v_producto_id IS NULL OR r.producto_id = v_producto_id)
    ),
    pronosticos_base AS (
        SELECT
            p.id AS producto_id,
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
            COALESCE(vh.unidades_vendidas_historicas, 0) AS unidades_vendidas_historicas,
            COALESCE(vh.dias_con_ventas, 0) AS dias_con_ventas,
            v_horizonte_dias AS horizonte_dias,
            v_ventana_historica_dias AS ventana_historica_dias,
            -- Demanda diaria promedio
            ROUND(
                COALESCE(vh.unidades_vendidas_historicas, 0) / CAST(v_ventana_historica_dias AS DECIMAL(10, 4)),
                4
            ) AS demanda_diaria_promedio,
            -- Demanda proyectada en el horizonte
            CEIL(
                (COALESCE(vh.unidades_vendidas_historicas, 0) / CAST(v_ventana_historica_dias AS DECIMAL(10, 4))) * v_horizonte_dias
            ) AS demanda_proyectada,
            -- Proveedor óptimo
            po.proveedor_id AS proveedor_sugerido_id,
            po.proveedor_nombre AS proveedor_sugerido_nombre,
            po.lead_time AS proveedor_lead_time_dias,
            po.costo_compra AS proveedor_costo_compra,
            -- Recomendación IA
            rr.recomendacion_id,
            rr.recomendacion_estado,
            rr.cantidad_sugerida_comprar AS recomendacion_cantidad_sugerida,
            rr.confianza_modelo AS recomendacion_confianza,
            rr.motivo_explicacion AS recomendacion_motivo,
            -- Serie histórica
            ss.serie_historica_json
        FROM producto p
        LEFT JOIN categoria c ON c.id = p.categoria_id AND c.deleted_at IS NULL
        LEFT JOIN unidad_medida um ON um.id = p.unidad_medida_id
        LEFT JOIN stock_acumulado sa ON sa.producto_id = p.id
        LEFT JOIN ventas_historicas vh ON vh.producto_id = p.id
        LEFT JOIN prov_optimo po ON po.producto_id = p.id AND po.rn = 1
        LEFT JOIN recomendacion_reciente rr ON rr.producto_id = p.id AND rr.rn = 1
        LEFT JOIN serie_semanal ss ON ss.producto_id = p.id
        WHERE p.negocio_id = v_negocio_id
          AND p.deleted_at IS NULL
          AND p.activo = 1
          AND (v_producto_id IS NULL OR p.id = v_producto_id)
          AND (v_categoria_id IS NULL OR p.categoria_id = v_categoria_id)
          AND (
              v_search IS NULL
              OR p.nombre LIKE CONCAT('%', v_search, '%')
              OR p.sku LIKE CONCAT('%', v_search, '%')
              OR p.codigo_barras LIKE CONCAT('%', v_search, '%')
          )
    ),
    pronosticos_clasificados AS (
        SELECT
            pb.*,
            -- Días de cobertura actual
            CASE
                WHEN pb.stock_disponible <= 0 THEN 0
                WHEN pb.demanda_diaria_promedio > 0 THEN FLOOR(pb.stock_disponible / pb.demanda_diaria_promedio)
                ELSE 999
            END AS dias_cobertura,
            -- Fecha estimada de quiebre
            CASE
                WHEN pb.stock_disponible <= 0 THEN CURRENT_DATE()
                WHEN pb.demanda_diaria_promedio > 0 AND FLOOR(pb.stock_disponible / pb.demanda_diaria_promedio) <= 365 THEN
                    DATE_ADD(CURRENT_DATE(), INTERVAL FLOOR(pb.stock_disponible / pb.demanda_diaria_promedio) DAY)
                ELSE NULL
            END AS fecha_estimada_quiebre,
            -- Estado del pronóstico
            CASE
                WHEN pb.stock_disponible <= 0 THEN 'SIN_STOCK'
                WHEN pb.demanda_diaria_promedio > 0 AND FLOOR(pb.stock_disponible / pb.demanda_diaria_promedio) <= v_horizonte_dias THEN 'QUIEBRE_INMINENTE'
                ELSE 'CUBIERTO'
            END AS estado_pronostico,
            -- Déficit proyectado en el horizonte
            GREATEST(0, pb.demanda_proyectada - pb.stock_disponible) AS deficit_proyectado,
            -- Inversión requerida para cubrir el déficit
            ROUND(
                GREATEST(0, pb.demanda_proyectada - pb.stock_disponible) * COALESCE(pb.proveedor_costo_compra, pb.costo_promedio, 0.0000),
                2
            ) AS inversion_requerida_estimada,
            -- Calidad estadística / Confianza
            CASE
                WHEN pb.dias_con_ventas >= 15 THEN 'ALTA'
                WHEN pb.dias_con_ventas >= 5 THEN 'MEDIA'
                ELSE 'BAJA'
            END AS nivel_confianza
        FROM pronosticos_base pb
    ),
    pronosticos_filtrados AS (
        SELECT pc.*
        FROM pronosticos_clasificados pc
        WHERE (
            v_riesgo_quiebre IS NULL
            OR v_riesgo_quiebre = 'TODOS'
            OR pc.estado_pronostico = v_riesgo_quiebre
        )
    )
    SELECT
        ROW_NUMBER() OVER (
            ORDER BY
                CASE WHEN v_ordenar_por = 'QUIEBRE_ASC' THEN
                    CASE
                        WHEN estado_pronostico = 'SIN_STOCK' THEN 1
                        WHEN estado_pronostico = 'QUIEBRE_INMINENTE' THEN 2
                        ELSE 3
                    END
                END ASC,
                CASE WHEN v_ordenar_por = 'QUIEBRE_ASC' THEN dias_cobertura END ASC,
                CASE WHEN v_ordenar_por = 'DEMANDA_DESC' THEN demanda_proyectada END DESC,
                CASE WHEN v_ordenar_por = 'DEFICIT_DESC' THEN deficit_proyectado END DESC,
                CASE WHEN v_ordenar_por = 'COBERTURA_ASC' THEN dias_cobertura END ASC,
                CASE WHEN v_ordenar_por = 'PRODUCTO_ASC' THEN producto_nombre END ASC,
                demanda_proyectada DESC,
                producto_nombre ASC
        ) AS fila_nro,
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
        unidades_vendidas_historicas,
        dias_con_ventas,
        horizonte_dias,
        ventana_historica_dias,
        demanda_diaria_promedio,
        demanda_proyectada,
        dias_cobertura,
        fecha_estimada_quiebre,
        estado_pronostico,
        deficit_proyectado,
        inversion_requerida_estimada,
        nivel_confianza,
        proveedor_sugerido_id,
        proveedor_sugerido_nombre,
        proveedor_lead_time_dias,
        proveedor_costo_compra,
        recomendacion_id,
        recomendacion_estado,
        recomendacion_cantidad_sugerida,
        recomendacion_confianza,
        recomendacion_motivo,
        serie_historica_json,
        -- Métricas consolidadas sobre el lote global
        COUNT(*) OVER() AS total_registros,
        SUM(CASE WHEN estado_pronostico IN ('SIN_STOCK', 'QUIEBRE_INMINENTE') THEN 1 ELSE 0 END) OVER() AS total_en_riesgo_quiebre,
        SUM(deficit_proyectado) OVER() AS total_deficit_unidades_global,
        SUM(inversion_requerida_estimada) OVER() AS total_inversion_requerida_global
    FROM pronosticos_filtrados
    ORDER BY fila_nro ASC
    LIMIT v_limite
    OFFSET v_offset;

END sp_block $$

DELIMITER ;
