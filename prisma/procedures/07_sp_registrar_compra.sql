-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_registrar_compra
-- DESCRIPCIÓN: Registra y procesa una compra de mercadería de manera atómica:
--   1. Valida multi-inquilino (negocio, sucursal, almacén destino, proveedor activo y usuario).
--   2. Parsea ítems mediante JSON_TABLE.
--   3. Valida productos y gestión de lotes:
--      - Si maneja_lotes = 1: valida código de lote y fecha de vencimiento no expirada.
--      - Registra automáticamente el lote en producto_lote si es nuevo (DISPONIBLE).
--   4. Genera la cabecera del movimiento (tipo ENTRADA_COMPRA).
--   5. Inserta las líneas en detalle_movimiento vinculando el lote resuelto.
--   6. Ejecuta sp_completar_movimiento para:
--      - Recalcular el Costo Promedio Ponderado del producto en base al inventario total.
--      - Incrementar las existencias físicas en el almacén de destino (sp_ajustar_stock_almacen).
--      - Marcar el movimiento como COMPLETADO con fecha de aplicación.
--   7. Actualiza el catálogo producto_proveedor con el costo de compra negociado.
--   8. Devuelve el ID del movimiento, monto total facturado y cantidad de ítems procesados.
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_registrar_compra`;

DELIMITER $$

CREATE PROCEDURE `sp_registrar_compra`(
    IN p_negocio_id CHAR(36),
    IN p_sucursal_id CHAR(36),
    IN p_almacen_destino_id CHAR(36),
    IN p_proveedor_id CHAR(36),
    IN p_usuario_id CHAR(36),
    IN p_comprobante_tipo VARCHAR(30),
    IN p_comprobante_numero VARCHAR(50),
    IN p_detalles_json JSON,
    OUT p_movimiento_id CHAR(36),
    OUT p_total_compra DECIMAL(12, 4),
    OUT p_items_procesados INT
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_sucursal_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_proveedor_id CHAR(36);
    DECLARE v_usuario_id CHAR(36);
    DECLARE v_comp_tipo VARCHAR(30);
    DECLARE v_comp_num VARCHAR(50);

    DECLARE v_almacen_valido INT DEFAULT 0;
    DECLARE v_proveedor_valido INT DEFAULT 0;
    DECLARE v_usuario_valido INT DEFAULT 0;
    DECLARE v_cant_items INT DEFAULT 0;

    DECLARE v_movimiento_id CHAR(36);
    DECLARE v_filas_mov INT DEFAULT 0;

    -- Handler ante cualquier error SQL: revierte transacción y libera recursos
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_compra_detalles;
        DROP TEMPORARY TABLE IF EXISTS tmp_lotes_resueltos;
        RESIGNAL;
    END;

    -- 1. Sanitización de parámetros iniciales
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_sucursal_id = NULLIF(TRIM(p_sucursal_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_destino_id), '');
    SET v_proveedor_id = NULLIF(TRIM(p_proveedor_id), '');
    SET v_usuario_id = NULLIF(TRIM(p_usuario_id), '');
    SET v_comp_tipo = UPPER(COALESCE(NULLIF(TRIM(p_comprobante_tipo), ''), 'FACTURA'));
    SET v_comp_num = UPPER(NULLIF(TRIM(p_comprobante_numero), ''));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para registrar la compra';
    END IF;

    IF v_sucursal_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID de la sucursal es requerido para registrar la compra';
    END IF;

    IF v_almacen_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del almacén de destino es requerido';
    END IF;

    IF v_proveedor_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del proveedor es requerido';
    END IF;

    IF v_usuario_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del usuario responsable es requerido';
    END IF;

    IF v_comp_num IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El número de comprobante de la compra es requerido (ej. F001-0004523)';
    END IF;

    IF p_detalles_json IS NULL OR JSON_TYPE(p_detalles_json) != 'ARRAY' OR JSON_LENGTH(p_detalles_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El parámetro p_detalles_json debe ser un array no vacío de productos comprados';
    END IF;

    -- 2. Iniciar Transacción Exclusiva
    START TRANSACTION;

    -- Validar almacén destino: debe pertenecer a la sucursal y al negocio, estar activo y no ser merma ni tránsito
    SELECT COUNT(*) INTO v_almacen_valido
      FROM almacen a
      INNER JOIN sucursal s ON s.id = a.sucursal_id
     WHERE a.id = v_almacen_id
       AND a.sucursal_id = v_sucursal_id
       AND s.negocio_id = v_negocio_id
       AND a.activo = 1
       AND a.tipo NOT IN ('TRANSITO', 'MERMA');

    IF v_almacen_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El almacén de destino no existe, está inactivo o no es apto para recepción de compras';
    END IF;

    -- Validar proveedor activo del negocio
    SELECT COUNT(*) INTO v_proveedor_valido
      FROM proveedor p
     WHERE p.id = v_proveedor_id
       AND p.negocio_id = v_negocio_id
       AND p.activo = 1
       AND p.deleted_at IS NULL;

    IF v_proveedor_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El proveedor seleccionado no existe, está inactivo o pertenece a otro negocio';
    END IF;

    -- Validar usuario activo con afiliación en el negocio
    SELECT COUNT(*) INTO v_usuario_valido
      FROM usuario_negocio un
      INNER JOIN usuario u ON u.id = un.usuario_id AND u.activo = 1 AND u.deleted_at IS NULL
     WHERE un.negocio_id = v_negocio_id
       AND un.usuario_id = v_usuario_id;

    IF v_usuario_valido = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'El usuario no tiene una asignación activa y válida para este negocio';
    END IF;

    -- 3. Parsear JSON a tabla temporal indexada
    DROP TEMPORARY TABLE IF EXISTS tmp_compra_detalles;
    CREATE TEMPORARY TABLE tmp_compra_detalles (
        idx INT PRIMARY KEY,
        producto_id CHAR(36) NOT NULL,
        cantidad INT NOT NULL,
        costo_unitario DECIMAL(12, 4) NOT NULL,
        descuento_unitario DECIMAL(12, 4) NOT NULL DEFAULT 0.0000,
        codigo_lote VARCHAR(60) NULL,
        fecha_fabricacion DATE NULL,
        fecha_vencimiento DATE NULL,
        lote_id CHAR(36) NULL,
        INDEX idx_tmp_prod (producto_id)
    ) ENGINE=InnoDB;

    INSERT INTO tmp_compra_detalles (
        idx,
        producto_id,
        cantidad,
        costo_unitario,
        descuento_unitario,
        codigo_lote,
        fecha_fabricacion,
        fecha_vencimiento
    )
    SELECT
        jt.idx,
        NULLIF(TRIM(jt.producto_id), ''),
        jt.cantidad,
        COALESCE(jt.costo_unitario, 0.0000),
        COALESCE(jt.descuento_unitario, 0.0000),
        NULLIF(TRIM(jt.codigo_lote), ''),
        jt.fecha_fabricacion,
        jt.fecha_vencimiento
    FROM JSON_TABLE(
        p_detalles_json,
        '$[*]' COLUMNS (
            idx FOR ORDINALITY,
            producto_id CHAR(36) PATH '$.producto_id',
            cantidad INT PATH '$.cantidad',
            costo_unitario DECIMAL(12, 4) PATH '$.costo_unitario',
            descuento_unitario DECIMAL(12, 4) PATH '$.descuento_unitario',
            codigo_lote VARCHAR(60) PATH '$.codigo_lote',
            fecha_fabricacion DATE PATH '$.fecha_fabricacion',
            fecha_vencimiento DATE PATH '$.fecha_vencimiento'
        )
    ) AS jt;

    SELECT COUNT(*) INTO v_cant_items FROM tmp_compra_detalles;
    IF v_cant_items = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La lista de ítems de compra está vacía';
    END IF;

    -- Validaciones de cantidad y costos
    IF EXISTS (SELECT 1 FROM tmp_compra_detalles WHERE cantidad <= 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cada ítem comprado debe tener una cantidad estrictamente mayor a cero';
    END IF;

    IF EXISTS (SELECT 1 FROM tmp_compra_detalles WHERE costo_unitario < 0.0000) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El costo unitario de compra no puede ser un valor negativo';
    END IF;

    IF EXISTS (SELECT 1 FROM tmp_compra_detalles WHERE descuento_unitario < 0.0000) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El descuento unitario no puede ser negativo';
    END IF;

    IF EXISTS (SELECT 1 FROM tmp_compra_detalles WHERE descuento_unitario > costo_unitario) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El descuento unitario no puede ser superior al costo unitario del producto';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM tmp_compra_detalles
         WHERE fecha_fabricacion IS NOT NULL
           AND fecha_vencimiento IS NOT NULL
           AND fecha_fabricacion > fecha_vencimiento
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'La fecha de fabricación no puede ser posterior a la fecha de vencimiento';
    END IF;

    -- Validar que todos los productos existan y pertenezcan al negocio
    IF EXISTS (
        SELECT 1
          FROM tmp_compra_detalles t
          LEFT JOIN producto p ON p.id = t.producto_id AND p.negocio_id = v_negocio_id AND p.activo = 1 AND p.deleted_at IS NULL
         WHERE p.id IS NULL
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Uno o más productos no existen, están inactivos o no pertenecen a tu negocio';
    END IF;

    -- 4. Procesar Lotes para productos que tienen maneja_lotes = 1
    BEGIN
        DECLARE v_done INT DEFAULT FALSE;
        DECLARE v_cur_idx INT;
        DECLARE v_cur_prod_id CHAR(36);
        DECLARE v_cur_cod_lote VARCHAR(60);
        DECLARE v_cur_fec_fab DATE;
        DECLARE v_cur_fec_ven DATE;
        DECLARE v_cur_maneja_lotes TINYINT(1);
        DECLARE v_found_lote_id CHAR(36);
        DECLARE v_new_lote_id CHAR(36);

        DECLARE cur_lotes CURSOR FOR
            SELECT t.idx, t.producto_id, t.codigo_lote, t.fecha_fabricacion, t.fecha_vencimiento, p.maneja_lotes
              FROM tmp_compra_detalles t
              INNER JOIN producto p ON p.id = t.producto_id;

        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = TRUE;

        OPEN cur_lotes;

        lote_loop: LOOP
            FETCH cur_lotes INTO
                v_cur_idx,
                v_cur_prod_id,
                v_cur_cod_lote,
                v_cur_fec_fab,
                v_cur_fec_ven,
                v_cur_maneja_lotes;

            IF v_done THEN
                LEAVE lote_loop;
            END IF;

            IF v_cur_maneja_lotes = 1 THEN
                -- Exigir código de lote y vencimiento obligatorio
                IF v_cur_cod_lote IS NULL THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'El código de lote es obligatorio para productos configurados con control de lotes';
                END IF;

                IF v_cur_fec_ven IS NULL THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'La fecha de vencimiento es obligatoria para productos configurados con control de lotes';
                END IF;

                IF v_cur_fec_ven <= CURRENT_DATE() THEN
                    SIGNAL SQLSTATE '45000'
                        SET MESSAGE_TEXT = 'No se puede recepcionar mercadería vencida o con fecha de caducidad igual a hoy';
                END IF;

                -- Buscar si el lote ya fue registrado previamente para este producto
                SET v_found_lote_id = NULL;
                SELECT id INTO v_found_lote_id
                  FROM producto_lote
                 WHERE producto_id = v_cur_prod_id
                   AND codigo_lote = v_cur_cod_lote
                 LIMIT 1;

                IF v_found_lote_id IS NOT NULL THEN
                    UPDATE tmp_compra_detalles
                       SET lote_id = v_found_lote_id
                     WHERE idx = v_cur_idx;
                ELSE
                    -- Generar e insertar nuevo lote en estado DISPONIBLE
                    SET v_new_lote_id = UUID();
                    INSERT INTO producto_lote (
                        id,
                        producto_id,
                        codigo_lote,
                        fecha_fabricacion,
                        fecha_vencimiento,
                        estado,
                        created_at
                    ) VALUES (
                        v_new_lote_id,
                        v_cur_prod_id,
                        v_cur_cod_lote,
                        v_cur_fec_fab,
                        v_cur_fec_ven,
                        'DISPONIBLE',
                        CURRENT_TIMESTAMP
                    );

                    UPDATE tmp_compra_detalles
                       SET lote_id = v_new_lote_id
                     WHERE idx = v_cur_idx;
                END IF;
            END IF;
        END LOOP lote_loop;

        CLOSE cur_lotes;
    END;

    -- 5. Generar movimiento de almacén ENTRADA_COMPRA en estado BORRADOR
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
        v_sucursal_id,
        NULL,
        v_almacen_id,
        v_proveedor_id,
        v_usuario_id,
        'ENTRADA_COMPRA',
        'BORRADOR',
        CONCAT('Compra ', v_comp_tipo, ' ', v_comp_num),
        v_comp_num,
        CURRENT_TIMESTAMP
    );

    -- 6. Insertar las líneas en detalle_movimiento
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
        t.descuento_unitario
    FROM tmp_compra_detalles t;

    -- 7. Ejecutar sp_completar_movimiento para ingresar el stock físico y recalcular costo promedio ponderado
    CALL sp_completar_movimiento(
        v_movimiento_id,
        v_negocio_id,
        0,
        v_filas_mov
    );

    -- 8. Actualizar o insertar catálogo producto_proveedor con el costo de compra negociado
    INSERT INTO producto_proveedor (
        id,
        producto_id,
        proveedor_id,
        costo_compra,
        updated_at
    )
    SELECT
        UUID(),
        t.producto_id,
        v_proveedor_id,
        t.costo_unitario,
        CURRENT_TIMESTAMP
    FROM tmp_compra_detalles t
    ON DUPLICATE KEY UPDATE
        costo_compra = VALUES(costo_compra),
        updated_at = CURRENT_TIMESTAMP;

    -- 9. Calcular totales y asignar parámetros de salida
    SELECT
        COUNT(*),
        COALESCE(SUM(cantidad * GREATEST(0.0000, costo_unitario - COALESCE(descuento_unitario, 0.0000))), 0.0000)
    INTO p_items_procesados, p_total_compra
    FROM tmp_compra_detalles;

    SET p_movimiento_id = v_movimiento_id;

    -- Limpieza y confirmación atómica
    DROP TEMPORARY TABLE IF EXISTS tmp_compra_detalles;
    COMMIT;

END sp_block$$

DELIMITER ;
