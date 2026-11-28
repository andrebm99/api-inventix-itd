-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_calcular_politicas_reposicion_rop
-- DESCRIPCIÓN: Calcula y actualiza las políticas de reposición de inventario
--   por almacén y producto (Stock de Seguridad, Punto de Reorden ROP y Stock Máximo):
--   1. Valida multi-inquilino (negocio activo y almacén opcional).
--   2. Selecciona el proveedor óptimo para cada producto desde producto_proveedor
--      (prioridad: preferente -> menor lead time -> menor costo de compra).
--   3. Calcula la demanda diaria promedio (d) basada en las ventas reales
--      (SALIDA_VENTA) de los últimos p_ventana_dias (default 30).
--   4. Aplica las fórmulas de la cadena de suministro:
--      - Stock de Seguridad (SS) = CEIL(d * MAX(1, ROUND(LT * 0.5)))
--      - Punto de Reorden (ROP)  = CEIL(d * LT) + SS
--      - Stock Máximo (S_max)    = ROP + CEIL(d * p_dias_cobertura) (default 14 días)
--   5. Realiza UPSERT atómico en la tabla fisica politica_reposicion.
--   6. Devuelve métricas de resumen en OUT params + el detalle clasificado.
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_calcular_politicas_reposicion_rop`;

DELIMITER $$

CREATE PROCEDURE `sp_calcular_politicas_reposicion_rop`(
    IN p_negocio_id CHAR(36),
    IN p_almacen_id CHAR(36),
    IN p_ventana_dias INT,
    IN p_dias_cobertura INT,
    OUT p_politicas_procesadas INT,
    OUT p_productos_con_demanda INT,
    OUT p_productos_en_reorden INT,
    OUT p_promedio_rop DECIMAL(10, 2)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_ventana_dias INT;
    DECLARE v_dias_cobertura INT;

    DECLARE v_negocio_valido INT DEFAULT 0;
    DECLARE v_almacen_valido INT DEFAULT 0;

    DECLARE v_total_politicas INT DEFAULT 0;
    DECLARE v_con_demanda INT DEFAULT 0;
    DECLARE v_en_reorden INT DEFAULT 0;
    DECLARE v_prom_rop DECIMAL(10, 2) DEFAULT 0.00;

    -- Handler ante cualquier error SQL: revierte transacción y propaga error
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_rop_calculo;
        RESIGNAL;
    END;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_ventana_dias = COALESCE(p_ventana_dias, 30);
    SET v_dias_cobertura = COALESCE(p_dias_cobertura, 14);

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para calcular políticas de reposición';
    END IF;

    IF v_ventana_dias <= 0 OR v_ventana_dias > 365 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La ventana de análisis debe estar entre 1 y 365 días';
    END IF;

    IF v_dias_cobertura <= 0 OR v_dias_cobertura > 180 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Los días de cobertura objetivo deben estar entre 1 y 180 días';
    END IF;

    -- 2. Validar negocio activo
    SELECT COUNT(*) INTO v_negocio_valido
      FROM negocio
     WHERE id = v_negocio_id
       AND activo = 1;

    IF v_negocio_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El negocio no existe o se encuentra inactivo';
    END IF;

    -- 3. Validar almacén específico (si se especificó)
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
                SET MESSAGE_TEXT = 'El almacén especificado no existe, está inactivo, es MERMAS_CUARENTENA o no pertenece al negocio';
        END IF;
    END IF;

    -- 4. Iniciar Transacción Exclusiva
    START TRANSACTION;

    -- 5. Tabla temporal para almacenar los cálculos por almacén y producto
    DROP TEMPORARY TABLE IF EXISTS tmp_rop_calculo;
    CREATE TEMPORARY TABLE tmp_rop_calculo (
        almacen_id CHAR(36) NOT NULL,
        almacen_nombre VARCHAR(120) NOT NULL,
        producto_id CHAR(36) NOT NULL,
        producto_nombre VARCHAR(200) NOT NULL,
        sku VARCHAR(64) NULL,
        proveedor_sugerido_id CHAR(36) NULL,
        proveedor_nombre VARCHAR(150) NULL,
        lead_time_dias INT NOT NULL DEFAULT 3,
        unidades_vendidas INT NOT NULL DEFAULT 0,
        demanda_diaria DECIMAL(10, 4) NOT NULL DEFAULT 0.0000,
        stock_seguridad INT NOT NULL DEFAULT 0,
        punto_reorden INT NOT NULL DEFAULT 0,
        stock_maximo INT NOT NULL DEFAULT 0,
        stock_actual INT NOT NULL DEFAULT 0,
        requiere_reorden TINYINT(1) NOT NULL DEFAULT 0,
        PRIMARY KEY (almacen_id, producto_id)
    ) ENGINE=InnoDB;

    -- 6. Insertar cálculos de ROP en una sola pasada usando CTE y Window Functions
    INSERT INTO tmp_rop_calculo (
        almacen_id,
        almacen_nombre,
        producto_id,
        producto_nombre,
        sku,
        proveedor_sugerido_id,
        proveedor_nombre,
        lead_time_dias,
        unidades_vendidas,
        demanda_diaria,
        stock_seguridad,
        punto_reorden,
        stock_maximo,
        stock_actual,
        requiere_reorden
    )
    WITH prov_optimo AS (
        -- Seleccionar el mejor acuerdo de proveedor por producto (preferente > menor lead time > menor costo)
        SELECT
            p.id AS producto_id,
            prv.id AS proveedor_id,
            prv.razon_social AS proveedor_nombre,
            COALESCE(pp.lead_time_dias, prv.lead_time_promedio_dias, 3) AS lead_time
        FROM producto p
        LEFT JOIN (
            SELECT
                producto_id,
                proveedor_id,
                lead_time_dias,
                costo_compra,
                es_preferente,
                ROW_NUMBER() OVER (
                    PARTITION BY producto_id
                    ORDER BY es_preferente DESC, lead_time_dias ASC, costo_compra ASC
                ) AS rn
            FROM producto_proveedor
        ) pp ON pp.producto_id = p.id AND pp.rn = 1
        LEFT JOIN proveedor prv ON prv.id = pp.proveedor_id AND prv.activo = 1 AND prv.deleted_at IS NULL
        WHERE p.negocio_id = v_negocio_id
          AND p.activo = 1
          AND p.deleted_at IS NULL
    ),
    ventas_por_almacen AS (
        -- Ventas reales completadas por almacén y producto en la ventana temporal
        SELECT
            m.almacen_origen_id AS almacen_id,
            dm.producto_id,
            COALESCE(SUM(dm.cantidad), 0) AS unidades
        FROM movimiento m
        INNER JOIN detalle_movimiento dm ON dm.movimiento_id = m.id
        WHERE m.negocio_id = v_negocio_id
          AND m.tipo = 'SALIDA_VENTA'
          AND m.fecha_aplicacion IS NOT NULL
          AND DATE(m.fecha_aplicacion) >= DATE_SUB(CURRENT_DATE(), INTERVAL v_ventana_dias DAY)
          AND m.almacen_origen_id IS NOT NULL
          AND m.almacen_destino_id IS NULL
          AND (v_almacen_id IS NULL OR m.almacen_origen_id = v_almacen_id)
        GROUP BY m.almacen_origen_id, dm.producto_id
    ),
    stock_disponible_almacen AS (
        -- Stock libre comercial (actual - reservada)
        SELECT
            sa.almacen_id,
            sa.producto_id,
            COALESCE(SUM(GREATEST(0, sa.cantidad_actual - sa.cantidad_reservada)), 0) AS saldo_disponible
        FROM stock_almacen sa
        WHERE (v_almacen_id IS NULL OR sa.almacen_id = v_almacen_id)
        GROUP BY sa.almacen_id, sa.producto_id
    ),
    combinatoria_almacen_producto AS (
        -- Cruzar cada almacén comercial activo con cada producto activo
        SELECT
            a.id AS almacen_id,
            a.nombre AS almacen_nombre,
            p.id AS producto_id,
            p.nombre AS producto_nombre,
            p.sku,
            po.proveedor_id AS proveedor_sugerido_id,
            po.proveedor_nombre,
            po.lead_time AS lead_time_dias,
            COALESCE(vpa.unidades, 0) AS unidades_vendidas,
            ROUND(COALESCE(vpa.unidades, 0) / CAST(v_ventana_dias AS DECIMAL(10, 4)), 4) AS demanda_diaria,
            COALESCE(sda.saldo_disponible, 0) AS stock_actual
        FROM almacen a
        INNER JOIN sucursal s ON s.id = a.sucursal_id
        CROSS JOIN producto p
        LEFT JOIN prov_optimo po ON po.producto_id = p.id
        LEFT JOIN ventas_por_almacen vpa ON vpa.almacen_id = a.id AND vpa.producto_id = p.id
        LEFT JOIN stock_disponible_almacen sda ON sda.almacen_id = a.id AND sda.producto_id = p.id
        WHERE s.negocio_id = v_negocio_id
          AND a.activo = 1
          AND a.deleted_at IS NULL
          AND a.tipo <> 'MERMAS_CUARENTENA'
          AND p.negocio_id = v_negocio_id
          AND p.activo = 1
          AND p.deleted_at IS NULL
          AND (v_almacen_id IS NULL OR a.id = v_almacen_id)
    )
    SELECT
        c.almacen_id,
        c.almacen_nombre,
        c.producto_id,
        c.producto_nombre,
        c.sku,
        c.proveedor_sugerido_id,
        c.proveedor_nombre,
        c.lead_time_dias,
        c.unidades_vendidas,
        c.demanda_diaria,
        -- Stock Seguridad: CEIL(d * MAX(1, ROUND(LT * 0.5)))
        CASE
            WHEN c.unidades_vendidas > 0 THEN CEIL(c.demanda_diaria * GREATEST(1, ROUND(c.lead_time_dias * 0.5)))
            ELSE 0
        END AS stock_seguridad,
        -- Punto de Reorden: CEIL(d * LT) + SS
        CASE
            WHEN c.unidades_vendidas > 0 THEN CEIL(c.demanda_diaria * c.lead_time_dias) + CEIL(c.demanda_diaria * GREATEST(1, ROUND(c.lead_time_dias * 0.5)))
            ELSE 0
        END AS punto_reorden,
        -- Stock Máximo: ROP + CEIL(d * dias_cobertura)
        CASE
            WHEN c.unidades_vendidas > 0 THEN
                CEIL(c.demanda_diaria * c.lead_time_dias)
                + CEIL(c.demanda_diaria * GREATEST(1, ROUND(c.lead_time_dias * 0.5)))
                + CEIL(c.demanda_diaria * v_dias_cobertura)
            ELSE 0
        END AS stock_maximo,
        c.stock_actual,
        -- Requiere reorden: si hay demanda histórica y el stock disponible actual es <= punto de reorden
        CASE
            WHEN c.unidades_vendidas > 0 AND c.stock_actual <= (CEIL(c.demanda_diaria * c.lead_time_dias) + CEIL(c.demanda_diaria * GREATEST(1, ROUND(c.lead_time_dias * 0.5)))) THEN 1
            ELSE 0
        END AS requiere_reorden
    FROM combinatoria_almacen_producto c;

    -- 7. Actualizar atómicamente la tabla fisica politica_reposicion (UPSERT)
    INSERT INTO politica_reposicion (
        id,
        producto_id,
        almacen_id,
        stock_seguridad,
        punto_reorden,
        stock_maximo,
        calculado_el
    )
    SELECT
        UUID(),
        t.producto_id,
        t.almacen_id,
        t.stock_seguridad,
        t.punto_reorden,
        t.stock_maximo,
        CURRENT_TIMESTAMP
    FROM tmp_rop_calculo t
    ON DUPLICATE KEY UPDATE
        stock_seguridad = VALUES(stock_seguridad),
        punto_reorden = VALUES(punto_reorden),
        stock_maximo = VALUES(stock_maximo),
        calculado_el = CURRENT_TIMESTAMP;

    -- 8. Calcular parámetros de salida consolidados
    SELECT
        COUNT(*),
        COALESCE(SUM(CASE WHEN unidades_vendidas > 0 THEN 1 ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN requiere_reorden = 1 THEN 1 ELSE 0 END), 0),
        ROUND(COALESCE(AVG(punto_reorden), 0.00), 2)
    INTO
        v_total_politicas,
        v_con_demanda,
        v_en_reorden,
        v_prom_rop
    FROM tmp_rop_calculo;

    SET p_politicas_procesadas = v_total_politicas;
    SET p_productos_con_demanda = v_con_demanda;
    SET p_productos_en_reorden = v_en_reorden;
    SET p_promedio_rop = v_prom_rop;

    -- 9. Devolver el listado completo para inspección y auditoría
    SELECT
        t.almacen_id,
        t.almacen_nombre,
        t.producto_id,
        t.producto_nombre,
        t.sku,
        t.proveedor_sugerido_id,
        t.proveedor_nombre,
        t.lead_time_dias,
        t.unidades_vendidas,
        t.demanda_diaria,
        t.stock_seguridad,
        t.punto_reorden,
        t.stock_maximo,
        t.stock_actual,
        t.requiere_reorden
    FROM tmp_rop_calculo t
    ORDER BY t.requiere_reorden DESC, t.almacen_nombre ASC, t.producto_nombre ASC;

    -- Limpieza y confirmación
    DROP TEMPORARY TABLE IF EXISTS tmp_rop_calculo;
    COMMIT;

END sp_block$$

DELIMITER ;
