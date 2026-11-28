-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_transferir_almacen
-- DESCRIPCIÓN: Ejecuta transferencias atómicas de stock entre almacenes/sucursales:
--   1. Valida multi-inquilino y restricciones lógicas:
--      - Almacenes de origen y destino deben pertenecer al mismo negocio.
--      - Almacén de origen != Almacén de destino.
--      - Ninguno de los dos almacenes puede ser de tipo MERMAS_CUARENTENA.
--   2. Parsea ítems vía JSON_TABLE a tmp_transfer_detalles.
--   3. Valida disponibilidad real de stock en el origen (Fail-Fast):
--      - Calcula el saldo neto disponible restando cantidad_reservada (comprometida).
--      - Acepta lotes en estado DISPONIBLE y POR_VENCER (siempre que fecha_vencimiento > hoy).
--      - Rechaza lotes VENCIDO, CUARENTENA o AGOTADO.
--   4. Genera automáticamente código de transferencia único (TRF-YYYYMMDD-XXXXXX) si no se provee.
--   5. Crea cabecera de movimiento (tipo TRASLADO_INTERNO) en estado BORRADOR.
--   6. Inserta líneas en detalle_movimiento asignando el costo promedio actual del producto.
--   7. Ejecuta sp_completar_movimiento para:
--      - Deducir existencias del almacén de origen (resolviendo por FEFO si lote_id no vino explícito).
--      - Incrementar existencias en el almacén de destino con el mismo lote.
--      - Marcar el movimiento como COMPLETADO con fecha de aplicación.
--   8. Devuelve movimiento_id, código de transferencia final, ítems procesados y total de unidades.
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_transferir_almacen`;

DELIMITER $$

CREATE PROCEDURE `sp_transferir_almacen`(
    IN p_negocio_id CHAR(36),
    IN p_usuario_id CHAR(36),
    IN p_almacen_origen_id CHAR(36),
    IN p_almacen_destino_id CHAR(36),
    IN p_motivo VARCHAR(255),
    IN p_codigo_transferencia VARCHAR(50),
    IN p_detalles_json JSON,
    OUT p_movimiento_id CHAR(36),
    OUT p_codigo_transferencia_final VARCHAR(50),
    OUT p_items_procesados INT,
    OUT p_total_unidades INT
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_usuario_id CHAR(36);
    DECLARE v_origen_id CHAR(36);
    DECLARE v_destino_id CHAR(36);
    DECLARE v_motivo VARCHAR(255);
    DECLARE v_codigo_trf VARCHAR(50);

    DECLARE v_origen_sucursal_id CHAR(36);
    DECLARE v_origen_valido INT DEFAULT 0;
    DECLARE v_destino_valido INT DEFAULT 0;
    DECLARE v_usuario_valido INT DEFAULT 0;
    DECLARE v_cant_items INT DEFAULT 0;

    DECLARE v_movimiento_id CHAR(36);
    DECLARE v_filas_mov INT DEFAULT 0;

    -- Handler ante cualquier error SQL: revierte transacción y libera recursos
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_transfer_detalles;
        RESIGNAL;
    END;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_usuario_id = NULLIF(TRIM(p_usuario_id), '');
    SET v_origen_id = NULLIF(TRIM(p_almacen_origen_id), '');
    SET v_destino_id = NULLIF(TRIM(p_almacen_destino_id), '');
    SET v_motivo = NULLIF(TRIM(p_motivo), '');
    SET v_codigo_trf = UPPER(NULLIF(TRIM(p_codigo_transferencia), ''));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para realizar la transferencia';
    END IF;

    IF v_usuario_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del usuario responsable es requerido';
    END IF;

    IF v_origen_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del almacén de origen es requerido';
    END IF;

    IF v_destino_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del almacén de destino es requerido';
    END IF;

    IF v_origen_id = v_destino_id THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El almacén de origen y destino no pueden ser el mismo';
    END IF;

    IF p_detalles_json IS NULL OR JSON_TYPE(p_detalles_json) != 'ARRAY' OR JSON_LENGTH(p_detalles_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El parámetro p_detalles_json debe ser un array no vacío de productos a transferir';
    END IF;

    -- 2. Iniciar Transacción Exclusiva
    START TRANSACTION;

    -- Validar almacén de origen: activo, del negocio y no de tipo MERMAS_CUARENTENA
    SELECT COUNT(*), MAX(a.sucursal_id)
      INTO v_origen_valido, v_origen_sucursal_id
      FROM almacen a
      INNER JOIN sucursal s ON s.id = a.sucursal_id
     WHERE a.id = v_origen_id
       AND s.negocio_id = v_negocio_id
       AND a.activo = 1
       AND a.deleted_at IS NULL
       AND a.tipo <> 'MERMAS_CUARENTENA';

    IF v_origen_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El almacén de origen no existe, está inactivo o es de tipo MERMAS_CUARENTENA no transferible';
    END IF;

    -- Validar almacén de destino: activo, del negocio y no de tipo MERMAS_CUARENTENA
    SELECT COUNT(*) INTO v_destino_valido
      FROM almacen a
      INNER JOIN sucursal s ON s.id = a.sucursal_id
     WHERE a.id = v_destino_id
       AND s.negocio_id = v_negocio_id
       AND a.activo = 1
       AND a.deleted_at IS NULL
       AND a.tipo <> 'MERMAS_CUARENTENA';

    IF v_destino_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El almacén de destino no existe, está inactivo, es MERMAS_CUARENTENA o pertenece a otro negocio';
    END IF;

    -- Validar usuario activo con asignación en el negocio
    SELECT COUNT(*) INTO v_usuario_valido
      FROM usuario_negocio un
      INNER JOIN usuario u ON u.id = un.usuario_id AND u.activo = 1 AND u.deleted_at IS NULL
     WHERE un.negocio_id = v_negocio_id
       AND un.usuario_id = v_usuario_id;

    IF v_usuario_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El usuario no tiene una asignación activa en este negocio para autorizar transferencias';
    END IF;

    -- 3. Parsear JSON a tabla temporal indexada
    DROP TEMPORARY TABLE IF EXISTS tmp_transfer_detalles;
    CREATE TEMPORARY TABLE tmp_transfer_detalles (
        idx INT PRIMARY KEY,
        producto_id CHAR(36) NOT NULL,
        lote_id CHAR(36) NULL,
        cantidad INT NOT NULL,
        costo_unitario DECIMAL(12, 4) NOT NULL DEFAULT 0.0000,
        INDEX idx_tmp_trf_prod (producto_id)
    ) ENGINE=InnoDB;

    INSERT INTO tmp_transfer_detalles (
        idx,
        producto_id,
        lote_id,
        cantidad,
        costo_unitario
    )
    SELECT
        jt.idx,
        NULLIF(TRIM(jt.producto_id), ''),
        NULLIF(TRIM(jt.lote_id), ''),
        jt.cantidad,
        0.0000
    FROM JSON_TABLE(
        p_detalles_json,
        '$[*]' COLUMNS (
            idx FOR ORDINALITY,
            producto_id CHAR(36) PATH '$.producto_id',
            lote_id CHAR(36) PATH '$.lote_id',
            cantidad INT PATH '$.cantidad'
        )
    ) AS jt;

    SELECT COUNT(*) INTO v_cant_items FROM tmp_transfer_detalles;
    IF v_cant_items = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La lista de ítems a transferir está vacía';
    END IF;

    -- Validaciones de cantidades
    IF EXISTS (SELECT 1 FROM tmp_transfer_detalles WHERE cantidad <= 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cada ítem a transferir debe tener una cantidad estrictamente mayor a cero';
    END IF;

    -- Validar existencia y estado de productos
    IF EXISTS (
        SELECT 1
          FROM tmp_transfer_detalles t
          LEFT JOIN producto p ON p.id = t.producto_id AND p.negocio_id = v_negocio_id AND p.activo = 1 AND p.deleted_at IS NULL
         WHERE p.id IS NULL
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Uno o más productos no existen, están inactivos o no pertenecen a tu negocio';
    END IF;

    -- Asignar costo promedio actual a los ítems para valorización del traslado
    UPDATE tmp_transfer_detalles t
    INNER JOIN producto p ON p.id = t.producto_id
       SET t.costo_unitario = COALESCE(p.costo_promedio, 0.0000);

    -- 4. Validar disponibilidad real de stock en el almacén de origen (Fail-Fast)
    BEGIN
        DECLARE v_chk_done INT DEFAULT FALSE;
        DECLARE v_chk_prod_id CHAR(36);
        DECLARE v_chk_lote_id CHAR(36);
        DECLARE v_chk_cant INT;
        DECLARE v_stock_disponible INT DEFAULT 0;
        DECLARE v_lote_estado VARCHAR(20) DEFAULT NULL;
        DECLARE v_lote_vencido INT DEFAULT 0;

        DECLARE cur_stock_chk CURSOR FOR
            SELECT producto_id, lote_id, cantidad
              FROM tmp_transfer_detalles;

        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_chk_done = TRUE;

        OPEN cur_stock_chk;

        chk_loop: LOOP
            FETCH cur_stock_chk INTO v_chk_prod_id, v_chk_lote_id, v_chk_cant;
            IF v_chk_done THEN
                LEAVE chk_loop;
            END IF;

            IF v_chk_lote_id IS NOT NULL THEN
                -- A) Lote específico: verificar disponibilidad real, estado y vencimiento
                SELECT COALESCE(GREATEST(0, s.cantidad_actual - s.cantidad_reservada), 0),
                       pl.estado,
                       (CASE WHEN pl.fecha_vencimiento <= CURRENT_DATE() THEN 1 ELSE 0 END)
                  INTO v_stock_disponible, v_lote_estado, v_lote_vencido
                  FROM stock_almacen s
                  INNER JOIN producto_lote pl ON pl.id = s.lote_id
                 WHERE s.almacen_id = v_origen_id
                   AND s.producto_id = v_chk_prod_id
                   AND s.lote_id = v_chk_lote_id
                 LIMIT 1;

                IF v_lote_vencido = 1 THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'El lote seleccionado para la transferencia se encuentra vencido y no puede trasladarse';
                END IF;

                IF v_lote_estado IS NOT NULL AND v_lote_estado NOT IN ('DISPONIBLE', 'POR_VENCER') THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'El lote seleccionado no está habilitado para transferencia (vencido, en cuarentena o agotado)';
                END IF;

                IF v_stock_disponible < v_chk_cant THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'Stock disponible insuficiente en el lote y almacén de origen para cubrir la cantidad solicitada';
                END IF;
            ELSE
                -- B) Sin lote específico: verificar stock disponible acumulado en el almacén de origen
                SELECT COALESCE(SUM(GREATEST(0, s.cantidad_actual - s.cantidad_reservada)), 0)
                  INTO v_stock_disponible
                  FROM stock_almacen s
                 WHERE s.almacen_id = v_origen_id
                   AND s.producto_id = v_chk_prod_id;

                IF v_stock_disponible < v_chk_cant THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'Stock disponible insuficiente en el almacén de origen para transferir este producto';
                END IF;
            END IF;
        END LOOP chk_loop;

        CLOSE cur_stock_chk;
    END;

    -- 5. Generar código correlativo de transferencia si no vino provisto
    IF v_codigo_trf IS NULL THEN
        SET v_codigo_trf = CONCAT(
            'TRF-',
            DATE_FORMAT(CURRENT_DATE(), '%Y%m%d'),
            '-',
            LPAD(FLOOR(RAND() * 900000 + 100000), 6, '0')
        );
    END IF;

    -- 6. Insertar cabecera de movimiento (TRASLADO_INTERNO)
    SET v_movimiento_id = UUID();

    INSERT INTO movimiento (
        id,
        negocio_id,
        sucursal_id,
        almacen_origen_id,
        almacen_destino_id,
        proveedor_id,
        usuario_creador_id,
        tipo,
        estado,
        motivo,
        codigo_transferencia,
        fecha_registro
    ) VALUES (
        v_movimiento_id,
        v_negocio_id,
        v_origen_sucursal_id,
        v_origen_id,
        v_destino_id,
        NULL,
        v_usuario_id,
        'TRASLADO_INTERNO',
        'BORRADOR',
        COALESCE(v_motivo, CONCAT('Traslado interno ', v_codigo_trf)),
        v_codigo_trf,
        CURRENT_TIMESTAMP
    );

    -- 7. Insertar detalle_movimiento
    INSERT INTO detalle_movimiento (
        id,
        movimiento_id,
        producto_id,
        lote_id,
        cantidad,
        costo_unitario,
        descuento_unitario
    )
    SELECT
        UUID(),
        v_movimiento_id,
        t.producto_id,
        t.lote_id,
        t.cantidad,
        t.costo_unitario,
        0.0000
    FROM tmp_transfer_detalles t;

    -- 8. Ejecutar sp_completar_movimiento para deducir de origen e ingresar a destino
    CALL sp_completar_movimiento(
        v_movimiento_id,
        v_negocio_id,
        0,
        v_filas_mov
    );

    -- 9. Asignar parámetros de salida
    SELECT
        COUNT(*),
        COALESCE(SUM(cantidad), 0)
    INTO p_items_procesados, p_total_unidades
    FROM tmp_transfer_detalles;

    SET p_movimiento_id = v_movimiento_id;
    SET p_codigo_transferencia_final = v_codigo_trf;

    -- Limpieza explícita y confirmación atómica
    DROP TEMPORARY TABLE IF EXISTS tmp_transfer_detalles;
    COMMIT;

END sp_block$$

DELIMITER ;
