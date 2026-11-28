-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_ejecutar_cierre_inventario
-- DESCRIPCIÓN: Ejecuta el snapshot formal de cierre de inventario
--   (DIARIO o MENSUAL) para auditoría contable y control de mermas:
--   1. Valida multi-inquilino (negocio y usuario ejecutor).
--   2. Soporta cierre global (todos los almacenes activos del negocio)
--      o por almacén específico.
--   3. Idempotencia y protección fiscal:
--      - Valida unicidad (almacen_id, fecha_cierre, tipo_periodo).
--      - Si p_sobrescribir = 0 y ya existe un cierre previo, aborta con SIGNAL.
--      - Si p_sobrescribir = 1, reemplaza atómicamente el snapshot anterior.
--   4. Calcula la ecuación fundamental de balance por ítem/lote:
--      cantidad_inicial + cantidad_entradas - cantidad_salidas = cantidad_final
--   5. Valoriza cada línea a costo promedio ponderado de corte y
--      consolida los totales en la cabecera cierre_inventario_periodo.
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_ejecutar_cierre_inventario`;

DELIMITER $$

CREATE PROCEDURE `sp_ejecutar_cierre_inventario`(
    IN p_negocio_id CHAR(36),
    IN p_usuario_id CHAR(36),
    IN p_almacen_id CHAR(36),
    IN p_fecha_cierre DATE,
    IN p_tipo_periodo VARCHAR(20),
    IN p_observaciones VARCHAR(255),
    IN p_sobrescribir TINYINT(1),
    OUT p_almacenes_procesados INT,
    OUT p_total_unidades_cerradas INT,
    OUT p_valor_total_cerrado DECIMAL(14, 4)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_usuario_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_fecha_cierre DATE;
    DECLARE v_tipo_periodo VARCHAR(20);
    DECLARE v_observaciones VARCHAR(255);
    DECLARE v_sobrescribir TINYINT(1);

    DECLARE v_negocio_valido INT DEFAULT 0;
    DECLARE v_usuario_valido INT DEFAULT 0;
    DECLARE v_almacen_valido INT DEFAULT 0;

    -- Variables para el cursor de almacenes
    DECLARE v_done_alm INT DEFAULT FALSE;
    DECLARE v_curr_almacen_id CHAR(36);
    DECLARE v_curr_sucursal_id CHAR(36);
    DECLARE v_curr_almacen_nombre VARCHAR(120);

    DECLARE v_cierre_id CHAR(36);
    DECLARE v_cierre_previo_id CHAR(36);
    DECLARE v_cierre_previo_count INT DEFAULT 0;

    DECLARE v_alm_unidades INT DEFAULT 0;
    DECLARE v_alm_valor DECIMAL(14, 4) DEFAULT 0.0000;

    DECLARE v_acum_almacenes INT DEFAULT 0;
    DECLARE v_acum_unidades INT DEFAULT 0;
    DECLARE v_acum_valor DECIMAL(14, 4) DEFAULT 0.0000;

    -- Cursor de almacenes activos a procesar
    DECLARE cur_almacenes CURSOR FOR
        SELECT a.id, a.sucursal_id, a.nombre
          FROM almacen a
          INNER JOIN sucursal s ON s.id = a.sucursal_id
         WHERE s.negocio_id = v_negocio_id
           AND a.activo = 1
           AND a.deleted_at IS NULL
           AND (v_almacen_id IS NULL OR a.id = v_almacen_id);

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done_alm = TRUE;

    -- Handler ante cualquier excepción SQL: revierte transacción y propaga error
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_cierre_items;
        RESIGNAL;
    END;

    -- 1. Sanitización de parámetros
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_usuario_id = NULLIF(TRIM(p_usuario_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_fecha_cierre = COALESCE(p_fecha_cierre, CURRENT_DATE());
    SET v_tipo_periodo = UPPER(COALESCE(NULLIF(TRIM(p_tipo_periodo), ''), 'DIARIO'));
    SET v_observaciones = COALESCE(NULLIF(TRIM(p_observaciones), ''), CONCAT('Cierre ', v_tipo_periodo, ' de inventario'));
    SET v_sobrescribir = COALESCE(p_sobrescribir, 0);

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para ejecutar el cierre';
    END IF;

    IF v_tipo_periodo NOT IN ('DIARIO', 'MENSUAL') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El tipo de período debe ser DIARIO o MENSUAL';
    END IF;

    IF v_fecha_cierre > CURRENT_DATE() THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No se puede ejecutar un cierre de inventario con fecha futura';
    END IF;

    -- 2. Validar negocio activo
    SELECT COUNT(*) INTO v_negocio_valido
      FROM negocio
     WHERE id = v_negocio_id
       AND activo = 1;

    IF v_negocio_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El negocio no existe o se encuentra inactivo';
    END IF;

    -- 3. Validar usuario responsable (si viene provisto)
    IF v_usuario_id IS NOT NULL THEN
        SELECT COUNT(*) INTO v_usuario_valido
          FROM usuario_negocio un
          INNER JOIN usuario u ON u.id = un.usuario_id AND u.activo = 1 AND u.deleted_at IS NULL
         WHERE un.negocio_id = v_negocio_id
           AND un.usuario_id = v_usuario_id;

        IF v_usuario_valido = 0 THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El usuario responsable no tiene una asignación activa en este negocio';
        END IF;
    END IF;

    -- 4. Validar almacén específico (si viene provisto)
    IF v_almacen_id IS NOT NULL THEN
        SELECT COUNT(*) INTO v_almacen_valido
          FROM almacen a
          INNER JOIN sucursal s ON s.id = a.sucursal_id
         WHERE a.id = v_almacen_id
           AND s.negocio_id = v_negocio_id
           AND a.activo = 1
           AND a.deleted_at IS NULL;

        IF v_almacen_valido = 0 THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El almacén especificado no existe, está inactivo o no pertenece al negocio';
        END IF;
    END IF;

    -- 5. Iniciar Transacción Exclusiva
    START TRANSACTION;

    -- Tabla temporal para calcular las existencias del almacén procesado
    DROP TEMPORARY TABLE IF EXISTS tmp_cierre_items;
    CREATE TEMPORARY TABLE tmp_cierre_items (
        secuencia INT AUTO_INCREMENT PRIMARY KEY,
        producto_id CHAR(36) NOT NULL,
        lote_id CHAR(36) NULL,
        cantidad_final INT NOT NULL DEFAULT 0,
        costo_unitario DECIMAL(12, 4) NOT NULL DEFAULT 0.0000,
        valor_total DECIMAL(14, 4) NOT NULL DEFAULT 0.0000,
        cantidad_entradas INT NOT NULL DEFAULT 0,
        cantidad_salidas INT NOT NULL DEFAULT 0,
        cantidad_inicial INT NOT NULL DEFAULT 0,
        INDEX idx_tmp_cierre_prod_lote (producto_id, lote_id)
    ) ENGINE=InnoDB;

    OPEN cur_almacenes;

    almacen_loop: LOOP
        FETCH cur_almacenes INTO v_curr_almacen_id, v_curr_sucursal_id, v_curr_almacen_nombre;
        IF v_done_alm THEN
            LEAVE almacen_loop;
        END IF;

        -- A) Verificar si ya existe cierre previo para este almacén, fecha y período
        SELECT COUNT(*), MAX(id)
          INTO v_cierre_previo_count, v_cierre_previo_id
          FROM cierre_inventario_periodo
         WHERE almacen_id = v_curr_almacen_id
           AND fecha_cierre = v_fecha_cierre
           AND tipo_periodo = v_tipo_periodo;

        IF v_cierre_previo_count > 0 THEN
            IF v_sobrescribir = 0 THEN
                SIGNAL SQLSTATE '45000'
                    SET MESSAGE_TEXT = 'Ya existe un cierre para este almacén en la fecha indicada. Active p_sobrescribir = 1 para actualizarlo';
            ELSE
                -- Si se autorizó sobrescribir, eliminar el cierre previo (cascada elimina detalles)
                DELETE FROM cierre_inventario_periodo
                 WHERE id = v_cierre_previo_id;
            END IF;
        END IF;

        -- Limpiar tabla temporal para el almacén actual
        TRUNCATE TABLE tmp_cierre_items;

        -- B) Insertar todas las existencias actuales de stock_almacen
        INSERT INTO tmp_cierre_items (
            producto_id,
            lote_id,
            cantidad_final,
            costo_unitario,
            valor_total
        )
        SELECT
            sa.producto_id,
            sa.lote_id,
            sa.cantidad_actual,
            COALESCE(p.costo_promedio, 0.0000),
            ROUND(sa.cantidad_actual * COALESCE(p.costo_promedio, 0.0000), 4)
        FROM stock_almacen sa
        INNER JOIN producto p ON p.id = sa.producto_id AND p.deleted_at IS NULL
        WHERE sa.almacen_id = v_curr_almacen_id;

        -- C) Incorporar productos que tuvieron movimientos en la fecha pero no están en stock_almacen
        INSERT INTO tmp_cierre_items (
            producto_id,
            lote_id,
            cantidad_final,
            costo_unitario,
            valor_total
        )
        SELECT DISTINCT
            dm.producto_id,
            dm.lote_id,
            0,
            COALESCE(p.costo_promedio, 0.0000),
            0.0000
        FROM movimiento m
        INNER JOIN detalle_movimiento dm ON dm.movimiento_id = m.id
        INNER JOIN producto p ON p.id = dm.producto_id AND p.deleted_at IS NULL
        WHERE m.fecha_aplicacion IS NOT NULL
          AND DATE(m.fecha_aplicacion) = v_fecha_cierre
          AND (m.almacen_origen_id = v_curr_almacen_id OR m.almacen_destino_id = v_curr_almacen_id)
          AND NOT EXISTS (
              SELECT 1 FROM stock_almacen sa
               WHERE sa.almacen_id = v_curr_almacen_id
                 AND sa.producto_id = dm.producto_id
                 AND (
                     (sa.lote_id IS NULL AND dm.lote_id IS NULL)
                     OR sa.lote_id = dm.lote_id
                 )
          );

        -- D) Calcular entradas del día para este almacén
        UPDATE tmp_cierre_items t
        SET t.cantidad_entradas = COALESCE((
            SELECT SUM(dm.cantidad)
              FROM movimiento m
              INNER JOIN detalle_movimiento dm ON dm.movimiento_id = m.id
             WHERE m.almacen_destino_id = v_curr_almacen_id
               AND dm.producto_id = t.producto_id
               AND (
                   (t.lote_id IS NULL AND dm.lote_id IS NULL)
                   OR dm.lote_id = t.lote_id
               )
               AND m.fecha_aplicacion IS NOT NULL
               AND DATE(m.fecha_aplicacion) = v_fecha_cierre
        ), 0);

        -- E) Calcular salidas del día para este almacén
        UPDATE tmp_cierre_items t
        SET t.cantidad_salidas = COALESCE((
            SELECT SUM(dm.cantidad)
              FROM movimiento m
              INNER JOIN detalle_movimiento dm ON dm.movimiento_id = m.id
             WHERE m.almacen_origen_id = v_curr_almacen_id
               AND dm.producto_id = t.producto_id
               AND (
                   (t.lote_id IS NULL AND dm.lote_id IS NULL)
                   OR dm.lote_id = t.lote_id
               )
               AND m.fecha_aplicacion IS NOT NULL
               AND DATE(m.fecha_aplicacion) = v_fecha_cierre
        ), 0);

        -- F) Calcular cantidad inicial aplicando la ecuación de balance:
        -- Inicial = Final - Entradas + Salidas
        UPDATE tmp_cierre_items
           SET cantidad_inicial = GREATEST(0, cantidad_final - cantidad_entradas + cantidad_salidas);

        -- G) Obtener totales del almacén
        SELECT
            COALESCE(SUM(cantidad_final), 0),
            COALESCE(SUM(valor_total), 0.0000)
        INTO v_alm_unidades, v_alm_valor
        FROM tmp_cierre_items;

        -- H) Crear cabecera de cierre_inventario_periodo
        SET v_cierre_id = UUID();

        INSERT INTO cierre_inventario_periodo (
            id,
            negocio_id,
            sucursal_id,
            almacen_id,
            fecha_cierre,
            tipo_periodo,
            total_unidades_cerradas,
            valor_total_inventario,
            ejecutado_por_usuario_id,
            observaciones,
            created_at
        ) VALUES (
            v_cierre_id,
            v_negocio_id,
            v_curr_sucursal_id,
            v_curr_almacen_id,
            v_fecha_cierre,
            v_tipo_periodo,
            v_alm_unidades,
            v_alm_valor,
            v_usuario_id,
            v_observaciones,
            CURRENT_TIMESTAMP
        );

        -- I) Insertar líneas detalladas en cierre_inventario_detalle
        INSERT INTO cierre_inventario_detalle (
            id,
            cierre_periodo_id,
            producto_id,
            lote_id,
            cantidad_inicial,
            cantidad_entradas,
            cantidad_salidas,
            cantidad_final,
            costo_unitario_corte,
            valor_total_linea
        )
        SELECT
            UUID(),
            v_cierre_id,
            t.producto_id,
            t.lote_id,
            t.cantidad_inicial,
            t.cantidad_entradas,
            t.cantidad_salidas,
            t.cantidad_final,
            t.costo_unitario,
            t.valor_total
        FROM tmp_cierre_items t;

        -- Acumular totales globales de la ejecución
        SET v_acum_almacenes = v_acum_almacenes + 1;
        SET v_acum_unidades = v_acum_unidades + v_alm_unidades;
        SET v_acum_valor = v_acum_valor + v_alm_valor;

    END LOOP almacen_loop;

    CLOSE cur_almacenes;

    -- Limpieza y asignación de parámetros de salida
    DROP TEMPORARY TABLE IF EXISTS tmp_cierre_items;

    SET p_almacenes_procesados = v_acum_almacenes;
    SET p_total_unidades_cerradas = v_acum_unidades;
    SET p_valor_total_cerrado = v_acum_valor;

    COMMIT;

END sp_block$$

DELIMITER ;
