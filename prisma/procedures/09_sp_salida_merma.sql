-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_salida_merma
-- DESCRIPCIÓN: Registra y ejecuta bajas de mercadería por rotura, deterioro, merma o vencimiento:
--   1. Valida multi-inquilino y almacenes:
--      - Almacén de origen debe pertenecer al negocio y estar activo.
--      - Almacén de destino es opcional:
--        * Si es NULL: Se ejecuta una baja física y descarte definitivo del inventario.
--        * Si se provee: Debe ser estrictamente un almacén de tipo 'MERMAS_CUARENTENA'.
--   2. Justificación obligatoria (mínimo 10 caracteres explicativos para auditoría).
--   3. Parsea ítems vía JSON_TABLE a tmp_merma_detalles.
--   4. Valida disponibilidad real en origen (Fail-Fast):
--      - Verifica que el saldo neto (actual - reservada) cubra la baja.
--      - Permite y gestiona lotes en estado VENCIDO y CUARENTENA (causa principal de merma).
--   5. Crea cabecera de movimiento (tipo SALIDA_MERMA) en estado BORRADOR.
--   6. Inserta líneas en detalle_movimiento valorizando la pérdida al costo promedio ponderado.
--   7. Ejecuta sp_completar_movimiento para:
--      - Deducir existencias físicas del almacén comercial de origen.
--      - Si se indicó almacén de destino, ingresa las unidades a MERMAS_CUARENTENA.
--      - Marcar el movimiento como COMPLETADO con fecha de aplicación.
--   8. Devuelve movimiento_id, ítems procesados, total de unidades y costo financiero de la pérdida.
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_salida_merma`;

DELIMITER $$

CREATE PROCEDURE `sp_salida_merma`(
    IN p_negocio_id CHAR(36),
    IN p_usuario_id CHAR(36),
    IN p_almacen_origen_id CHAR(36),
    IN p_almacen_destino_id CHAR(36),
    IN p_motivo VARCHAR(255),
    IN p_detalles_json JSON,
    OUT p_movimiento_id CHAR(36),
    OUT p_items_procesados INT,
    OUT p_total_unidades INT,
    OUT p_costo_total_perdida DECIMAL(12, 4)
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_usuario_id CHAR(36);
    DECLARE v_origen_id CHAR(36);
    DECLARE v_destino_id CHAR(36);
    DECLARE v_motivo VARCHAR(255);

    DECLARE v_origen_sucursal_id CHAR(36);
    DECLARE v_origen_valido INT DEFAULT 0;
    DECLARE v_destino_valido INT DEFAULT 0;
    DECLARE v_usuario_valido INT DEFAULT 0;
    DECLARE v_cant_items INT DEFAULT 0;

    DECLARE v_movimiento_id CHAR(36);
    DECLARE v_filas_mov INT DEFAULT 0;

    -- Handler transaccional ante cualquier error SQL
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_merma_detalles;
        RESIGNAL;
    END;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_usuario_id = NULLIF(TRIM(p_usuario_id), '');
    SET v_origen_id = NULLIF(TRIM(p_almacen_origen_id), '');
    SET v_destino_id = NULLIF(TRIM(p_almacen_destino_id), '');
    SET v_motivo = NULLIF(TRIM(p_motivo), '');

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para dar salida por merma';
    END IF;

    IF v_usuario_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del usuario responsable es requerido';
    END IF;

    IF v_origen_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del almacén de origen es requerido';
    END IF;

    IF v_motivo IS NULL OR CHAR_LENGTH(v_motivo) < 10 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El motivo de la merma es obligatorio y debe tener al menos 10 caracteres explicativos (ej. Rotura, Caducidad, Defecto de fábrica)';
    END IF;

    IF p_detalles_json IS NULL OR JSON_TYPE(p_detalles_json) != 'ARRAY' OR JSON_LENGTH(p_detalles_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El parámetro p_detalles_json debe ser un array no vacío de productos en merma';
    END IF;

    -- 2. Iniciar Transacción Exclusiva
    START TRANSACTION;

    -- Validar almacén de origen: debe pertenecer a una sucursal del negocio y estar activo
    SELECT COUNT(*), MAX(a.sucursal_id)
      INTO v_origen_valido, v_origen_sucursal_id
      FROM almacen a
      INNER JOIN sucursal s ON s.id = a.sucursal_id
     WHERE a.id = v_origen_id
       AND s.negocio_id = v_negocio_id
       AND a.activo = 1
       AND a.deleted_at IS NULL;

    IF v_origen_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El almacén de origen no existe, está inactivo o no pertenece a este negocio';
    END IF;

    -- Validar almacén de destino (si viene especificado, debe ser estrictamente MERMAS_CUARENTENA)
    IF v_destino_id IS NOT NULL THEN
        IF v_destino_id = v_origen_id THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El almacén de destino no puede ser idéntico al almacén de origen';
        END IF;

        SELECT COUNT(*) INTO v_destino_valido
          FROM almacen a
          INNER JOIN sucursal s ON s.id = a.sucursal_id
         WHERE a.id = v_destino_id
           AND s.negocio_id = v_negocio_id
           AND a.activo = 1
           AND a.deleted_at IS NULL
           AND a.tipo = 'MERMAS_CUARENTENA';

        IF v_destino_valido = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'El almacén de destino para mermas debe ser exclusivamente de tipo MERMAS_CUARENTENA y pertenecer al negocio';
        END IF;
    END IF;

    -- Validar usuario activo con membresía en el negocio
    SELECT COUNT(*) INTO v_usuario_valido
      FROM usuario_negocio un
      INNER JOIN usuario u ON u.id = un.usuario_id AND u.activo = 1 AND u.deleted_at IS NULL
     WHERE un.negocio_id = v_negocio_id
       AND un.usuario_id = v_usuario_id;

    IF v_usuario_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El usuario no tiene una asignación activa en este negocio para autorizar salidas de merma';
    END IF;

    -- 3. Parsear JSON a tabla temporal indexada
    DROP TEMPORARY TABLE IF EXISTS tmp_merma_detalles;
    CREATE TEMPORARY TABLE tmp_merma_detalles (
        idx INT PRIMARY KEY,
        producto_id CHAR(36) NOT NULL,
        lote_id CHAR(36) NULL,
        cantidad INT NOT NULL,
        costo_unitario DECIMAL(12, 4) NOT NULL DEFAULT 0.0000,
        INDEX idx_tmp_mrm_prod (producto_id)
    ) ENGINE=InnoDB;

    INSERT INTO tmp_merma_detalles (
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

    SELECT COUNT(*) INTO v_cant_items FROM tmp_merma_detalles;
    IF v_cant_items = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La lista de ítems en merma está vacía';
    END IF;

    -- Validar cantidades estrictamente positivas
    IF EXISTS (SELECT 1 FROM tmp_merma_detalles WHERE cantidad <= 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cada ítem en merma debe tener una cantidad estrictamente mayor a cero';
    END IF;

    -- Validar existencia y pertenencia de productos
    IF EXISTS (
        SELECT 1
          FROM tmp_merma_detalles t
          LEFT JOIN producto p ON p.id = t.producto_id AND p.negocio_id = v_negocio_id AND p.activo = 1 AND p.deleted_at IS NULL
         WHERE p.id IS NULL
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Uno o más productos no existen, están inactivos o no pertenecen a tu negocio';
    END IF;

    -- Asignar costo promedio actual para valorizar la pérdida contable de la merma
    UPDATE tmp_merma_detalles t
    INNER JOIN producto p ON p.id = t.producto_id
       SET t.costo_unitario = COALESCE(p.costo_promedio, 0.0000);

    -- 4. Validar disponibilidad física en origen (Fail-Fast)
    -- En merma SÍ se permite descargar lotes vencidos o en cuarentena, pero NO saldo insuficiente
    BEGIN
        DECLARE v_chk_done INT DEFAULT FALSE;
        DECLARE v_chk_prod_id CHAR(36);
        DECLARE v_chk_lote_id CHAR(36);
        DECLARE v_chk_cant INT;
        DECLARE v_stock_disponible INT DEFAULT 0;

        DECLARE cur_merma_chk CURSOR FOR
            SELECT producto_id, lote_id, cantidad
              FROM tmp_merma_detalles;

        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_chk_done = TRUE;

        OPEN cur_merma_chk;

        chk_loop: LOOP
            FETCH cur_merma_chk INTO v_chk_prod_id, v_chk_lote_id, v_chk_cant;
            IF v_chk_done THEN
                LEAVE chk_loop;
            END IF;

            IF v_chk_lote_id IS NOT NULL THEN
                -- A) Si se especificó un lote: verificar saldo neto en el almacén de origen
                SELECT COALESCE(GREATEST(0, s.cantidad_actual - s.cantidad_reservada), 0)
                  INTO v_stock_disponible
                  FROM stock_almacen s
                 WHERE s.almacen_id = v_origen_id
                   AND s.producto_id = v_chk_prod_id
                   AND s.lote_id = v_chk_lote_id
                 LIMIT 1;

                IF v_stock_disponible < v_chk_cant THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'Stock disponible insuficiente en el lote y almacén de origen para dar salida por merma';
                END IF;
            ELSE
                -- B) Si lote_id es nulo: verificar saldo total disponible del producto en el origen
                SELECT COALESCE(SUM(GREATEST(0, s.cantidad_actual - s.cantidad_reservada)), 0)
                  INTO v_stock_disponible
                  FROM stock_almacen s
                 WHERE s.almacen_id = v_origen_id
                   AND s.producto_id = v_chk_prod_id;

                IF v_stock_disponible < v_chk_cant THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'Stock total disponible insuficiente en el almacén de origen para dar salida a la merma solicitada';
                END IF;
            END IF;
        END LOOP chk_loop;

        CLOSE cur_merma_chk;
    END;

    -- 5. Generar cabecera de movimiento (SALIDA_MERMA)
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
        'SALIDA_MERMA',
        'BORRADOR',
        v_motivo,
        NULL,
        CURRENT_TIMESTAMP
    );

    -- 6. Insertar detalle_movimiento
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
    FROM tmp_merma_detalles t;

    -- 7. Ejecutar sp_completar_movimiento para aplicar la baja física al stock
    CALL sp_completar_movimiento(
        v_movimiento_id,
        v_negocio_id,
        0,
        v_filas_mov
    );

    -- 8. Asignar parámetros de salida y cálculo de pérdida económica
    SELECT
        COUNT(*),
        COALESCE(SUM(cantidad), 0),
        COALESCE(SUM(cantidad * costo_unitario), 0.0000)
    INTO p_items_procesados, p_total_unidades, p_costo_total_perdida
    FROM tmp_merma_detalles;

    SET p_movimiento_id = v_movimiento_id;

    -- Limpieza y confirmación atómica
    DROP TEMPORARY TABLE IF EXISTS tmp_merma_detalles;
    COMMIT;

END sp_block$$

DELIMITER ;
