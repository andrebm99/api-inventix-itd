-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_calcular_clasificacion_abc
-- DESCRIPCIÓN: Ejecuta el análisis de Pareto (80/20) para la clasificación
--   ABC de inventarios según el valor económico de consumo/rotación:
--   1. Valida multi-inquilino (negocio_id activo).
--   2. Define ventana temporal [fecha_corte - ventana_dias, fecha_corte].
--   3. Obtiene el consumo por producto a partir de movimientos SALIDA_VENTA
--      aplicados (fecha_aplicacion IS NOT NULL).
--   4. Calcula la participación individual y acumulada mediante funciones
--      de ventana de MySQL 8.0 (SUM() OVER):
--      - Clase A: Hasta el 80% del valor total acumulado (artículos estrella).
--      - Clase B: Entre el 80% y 95% (artículos de rotación intermedia).
--      - Clase C: Restante (> 95% o sin ventas en el período).
--   5. Actualiza atómicamente la tabla clasificacion_abc y retorna
--      métricas de cabecera en OUT params + el detalle clasificado.
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_calcular_clasificacion_abc`;

DELIMITER $$

CREATE PROCEDURE `sp_calcular_clasificacion_abc`(
    IN p_negocio_id CHAR(36),
    IN p_ventana_dias INT,
    IN p_fecha_corte DATE,
    OUT p_total_productos INT,
    OUT p_clase_a INT,
    OUT p_clase_b INT,
    OUT p_clase_c INT,
    OUT p_valor_total_consumo DECIMAL(14, 4)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_ventana_dias INT;
    DECLARE v_fecha_corte DATE;
    DECLARE v_periodo_inicio DATE;
    DECLARE v_periodo_fin DATE;

    DECLARE v_negocio_valido INT DEFAULT 0;
    DECLARE v_total_consumo DECIMAL(14, 4) DEFAULT 0.0000;
    DECLARE v_total_prod INT DEFAULT 0;
    DECLARE v_cant_a INT DEFAULT 0;
    DECLARE v_cant_b INT DEFAULT 0;
    DECLARE v_cant_c INT DEFAULT 0;

    -- Handler ante cualquier error SQL: revierte transacción y propaga error
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_abc_calculo;
        RESIGNAL;
    END;

    -- 1. Sanitización de parámetros
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_ventana_dias = COALESCE(p_ventana_dias, 30);
    SET v_fecha_corte = COALESCE(p_fecha_corte, CURRENT_DATE());

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para calcular la clasificación ABC';
    END IF;

    IF v_ventana_dias <= 0 OR v_ventana_dias > 365 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La ventana de análisis debe estar entre 1 y 365 días';
    END IF;

    IF v_fecha_corte > CURRENT_DATE() THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La fecha de corte no puede ser una fecha futura';
    END IF;

    SET v_periodo_fin = v_fecha_corte;
    SET v_periodo_inicio = DATE_SUB(v_periodo_fin, INTERVAL v_ventana_dias DAY);

    -- 2. Validar que el negocio exista y esté activo
    SELECT COUNT(*) INTO v_negocio_valido
      FROM negocio
     WHERE id = v_negocio_id
       AND activo = 1;

    IF v_negocio_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El negocio no existe o se encuentra inactivo';
    END IF;

    -- 3. Iniciar Transacción Exclusiva
    START TRANSACTION;

    -- 4. Tabla temporal para el resultado del cálculo
    DROP TEMPORARY TABLE IF EXISTS tmp_abc_calculo;
    CREATE TEMPORARY TABLE tmp_abc_calculo (
        producto_id CHAR(36) PRIMARY KEY,
        nombre VARCHAR(200) NOT NULL,
        sku VARCHAR(64) NULL,
        precio_venta_base DECIMAL(12, 2) NOT NULL,
        unidades_salida INT NOT NULL DEFAULT 0,
        valor_consumo DECIMAL(14, 4) NOT NULL DEFAULT 0.0000,
        porcentaje_participacion DECIMAL(5, 2) NOT NULL DEFAULT 0.00,
        clase ENUM('A', 'B', 'C') NOT NULL DEFAULT 'C'
    ) ENGINE=InnoDB;

    -- 5. Poblar tmp_abc_calculo en una sola pasada usando CTE y Window Functions
    INSERT INTO tmp_abc_calculo (
        producto_id,
        nombre,
        sku,
        precio_venta_base,
        unidades_salida,
        valor_consumo,
        porcentaje_participacion,
        clase
    )
    WITH ventas_resumen AS (
        SELECT
            p.id AS producto_id,
            p.nombre,
            p.sku,
            COALESCE(p.precio_venta_base, 0.00) AS precio_venta_base,
            COALESCE(SUM(dm.cantidad), 0) AS unidades,
            ROUND(COALESCE(SUM(dm.cantidad), 0) * COALESCE(p.precio_venta_base, 0.00), 4) AS valor_consumo
        FROM producto p
        LEFT JOIN detalle_movimiento dm ON dm.producto_id = p.id
        LEFT JOIN movimiento m ON m.id = dm.movimiento_id
                              AND m.negocio_id = v_negocio_id
                              AND m.tipo = 'SALIDA_VENTA'
                              AND m.fecha_aplicacion IS NOT NULL
                              AND DATE(m.fecha_aplicacion) >= v_periodo_inicio
                              AND DATE(m.fecha_aplicacion) <= v_periodo_fin
                              AND m.almacen_origen_id IS NOT NULL
                              AND m.almacen_destino_id IS NULL
        WHERE p.negocio_id = v_negocio_id
          AND p.activo = 1
          AND p.deleted_at IS NULL
        GROUP BY p.id, p.nombre, p.sku, p.precio_venta_base
    ),
    totales_pareto AS (
        SELECT
            producto_id,
            nombre,
            sku,
            precio_venta_base,
            unidades,
            valor_consumo,
            SUM(valor_consumo) OVER () AS total_negocio,
            SUM(valor_consumo) OVER (
                ORDER BY valor_consumo DESC, producto_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
            ) AS acumulado_negocio
        FROM ventas_resumen
    )
    SELECT
        producto_id,
        nombre,
        sku,
        precio_venta_base,
        unidades,
        valor_consumo,
        CASE
            WHEN total_negocio > 0 THEN ROUND((valor_consumo / total_negocio) * 100, 2)
            ELSE 0.00
        END AS porcentaje_participacion,
        CASE
            WHEN valor_consumo <= 0 THEN 'C'
            WHEN total_negocio > 0 AND (acumulado_negocio / total_negocio) * 100 <= 80.00 THEN 'A'
            WHEN total_negocio > 0 AND (acumulado_negocio / total_negocio) * 100 <= 95.00 THEN 'B'
            ELSE 'C'
        END AS clase
    FROM totales_pareto;

    -- 6. Obtener métricas consolidadas
    SELECT
        COUNT(*),
        COALESCE(SUM(valor_consumo), 0.0000),
        COALESCE(SUM(CASE WHEN clase = 'A' THEN 1 ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN clase = 'B' THEN 1 ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN clase = 'C' THEN 1 ELSE 0 END), 0)
    INTO
        v_total_prod,
        v_total_consumo,
        v_cant_a,
        v_cant_b,
        v_cant_c
    FROM tmp_abc_calculo;

    IF v_total_prod = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El negocio no cuenta con productos activos para clasificar';
    END IF;

    -- 7. Actualizar atómicamente la tabla física clasificacion_abc
    DELETE FROM clasificacion_abc
     WHERE negocio_id = v_negocio_id;

    INSERT INTO clasificacion_abc (
        id,
        negocio_id,
        producto_id,
        periodo_inicio,
        periodo_fin,
        clase,
        valor_consumo,
        porcentaje_participacion,
        calculado_el
    )
    SELECT
        UUID(),
        v_negocio_id,
        t.producto_id,
        v_periodo_inicio,
        v_periodo_fin,
        t.clase,
        t.valor_consumo,
        t.porcentaje_participacion,
        CURRENT_TIMESTAMP
    FROM tmp_abc_calculo t;

    -- 8. Asignar parámetros de salida
    SET p_total_productos = v_total_prod;
    SET p_clase_a = v_cant_a;
    SET p_clase_b = v_cant_b;
    SET p_clase_c = v_cant_c;
    SET p_valor_total_consumo = v_total_consumo;

    -- 9. Devolver el listado completo ordenado por valor de consumo decreciente
    SELECT
        t.producto_id,
        t.nombre,
        t.sku,
        t.precio_venta_base,
        t.unidades_salida,
        t.valor_consumo,
        t.porcentaje_participacion,
        t.clase,
        DATE_FORMAT(v_periodo_inicio, '%Y-%m-%d') AS periodo_inicio,
        DATE_FORMAT(v_periodo_fin, '%Y-%m-%d') AS periodo_fin
    FROM tmp_abc_calculo t
    ORDER BY t.valor_consumo DESC, t.nombre ASC;

    -- Limpieza y confirmación
    DROP TEMPORARY TABLE IF EXISTS tmp_abc_calculo;
    COMMIT;

END sp_block$$

DELIMITER ;
