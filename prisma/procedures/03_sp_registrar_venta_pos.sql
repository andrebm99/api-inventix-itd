USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_registrar_venta_pos`;

DELIMITER $$

CREATE PROCEDURE `sp_registrar_venta_pos`(
    IN p_negocio_id CHAR(36),
    IN p_sucursal_id CHAR(36),
    IN p_almacen_id CHAR(36),
    IN p_usuario_id CHAR(36),
    IN p_tipo_comprobante VARCHAR(20),
    IN p_numero_comprobante VARCHAR(50),
    IN p_descuento_global DECIMAL(12, 2),
    IN p_tasa_impuesto DECIMAL(6, 4),
    IN p_detalles_json JSON,
    IN p_pagos_json JSON,
    OUT p_venta_id CHAR(36),
    OUT p_numero_comprobante_final VARCHAR(50),
    OUT p_movimiento_id CHAR(36),
    OUT p_total_final DECIMAL(12, 2)
)
sp_block: BEGIN
    DECLARE v_almacen_tipo VARCHAR(30) DEFAULT NULL;
    DECLARE v_usuario_valido INT DEFAULT 0;
    DECLARE v_num_comp VARCHAR(50) DEFAULT NULL;
    DECLARE v_tipo_comp VARCHAR(20) DEFAULT 'BOLETA';
    DECLARE v_prefix VARCHAR(10) DEFAULT 'B001';
    DECLARE v_count_ventas INT DEFAULT 0;

    DECLARE v_subtotal DECIMAL(12, 2) DEFAULT 0.00;
    DECLARE v_descuento_global DECIMAL(12, 2) DEFAULT 0.00;
    DECLARE v_base_imponible DECIMAL(12, 2) DEFAULT 0.00;
    DECLARE v_tasa_impuesto DECIMAL(6, 4) DEFAULT 0.0000;
    DECLARE v_impuesto DECIMAL(12, 2) DEFAULT 0.00;
    DECLARE v_total DECIMAL(12, 2) DEFAULT 0.00;
    DECLARE v_total_pagado DECIMAL(12, 2) DEFAULT 0.00;

    DECLARE v_movimiento_id CHAR(36);
    DECLARE v_venta_id CHAR(36);
    DECLARE v_filas_mov INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_venta_detalles;
        DROP TEMPORARY TABLE IF EXISTS tmp_venta_pagos;
        RESIGNAL;
    END;

    -- 1. Validaciones básicas de parámetros
    IF p_negocio_id IS NULL OR TRIM(p_negocio_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio no puede ser nulo o vacío';
    END IF;

    IF p_sucursal_id IS NULL OR TRIM(p_sucursal_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID de la sucursal no puede ser nulo o vacío';
    END IF;

    IF p_almacen_id IS NULL OR TRIM(p_almacen_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del almacén no puede ser nulo o vacío';
    END IF;

    IF p_usuario_id IS NULL OR TRIM(p_usuario_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del usuario emisor no puede ser nulo o vacío';
    END IF;

    IF p_detalles_json IS NULL OR JSON_LENGTH(p_detalles_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La venta debe contener al menos un producto en el detalle';
    END IF;

    IF p_pagos_json IS NULL OR JSON_LENGTH(p_pagos_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La venta debe registrar al menos un método de pago';
    END IF;

    START TRANSACTION;

    -- Bloquear fila del negocio para serializar correlativos y validar existencia
    SELECT COUNT(*) INTO v_usuario_valido
      FROM negocio n
      INNER JOIN sucursal s ON s.negocio_id = n.id AND s.id = p_sucursal_id AND s.deleted_at IS NULL AND s.activo = 1
      INNER JOIN usuario_negocio un ON un.negocio_id = n.id AND un.usuario_id = p_usuario_id AND un.activo = 1
      INNER JOIN usuario u ON u.id = un.usuario_id AND u.deleted_at IS NULL AND u.activo = 1
     WHERE n.id = p_negocio_id
       AND n.deleted_at IS NULL
       AND n.activo = 1
       FOR UPDATE;

    IF v_usuario_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Negocio, sucursal o usuario emisor no válidos o inactivos';
    END IF;

    -- 2. Validar que el almacén exista, pertenezca a la sucursal y no sea merma/cuarentena
    SELECT tipo INTO v_almacen_tipo
      FROM almacen
     WHERE id = p_almacen_id
       AND sucursal_id = p_sucursal_id
       AND deleted_at IS NULL
       AND activo = 1
     LIMIT 1;

    IF v_almacen_tipo IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El almacén de despacho no existe, está inactivo o no pertenece a la sucursal indicada';
    END IF;

    IF v_almacen_tipo = 'MERMAS_CUARENTENA' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No se pueden emitir ventas desde un almacén tipificado como MERMAS_CUARENTENA';
    END IF;

    -- 3. Autogeneración de correlativo si no fue provisto
    SET v_num_comp = TRIM(COALESCE(p_numero_comprobante, ''));
    IF v_num_comp = '' THEN
        SET v_tipo_comp = UPPER(COALESCE(NULLIF(TRIM(p_tipo_comprobante), ''), 'BOLETA'));
        IF v_tipo_comp = 'FACTURA' THEN
            SET v_prefix = 'F001';
        ELSEIF v_tipo_comp = 'TICKET' THEN
            SET v_prefix = 'T001';
        ELSE
            SET v_prefix = 'B001';
        END IF;

        SELECT COUNT(*) INTO v_count_ventas
          FROM venta
         WHERE negocio_id = p_negocio_id;

        SET v_num_comp = CONCAT(v_prefix, '-', LPAD(v_count_ventas + 1, 6, '0'));
    END IF;

    -- 4. Procesar y cargar detalles desde JSON en tabla temporal
    DROP TEMPORARY TABLE IF EXISTS tmp_venta_detalles;
    CREATE TEMPORARY TABLE tmp_venta_detalles (
        id CHAR(36),
        producto_id CHAR(36),
        lote_id CHAR(36),
        cantidad INT,
        precio_unitario DECIMAL(12, 2),
        descuento DECIMAL(12, 2),
        subtotal_linea DECIMAL(12, 2),
        costo_promedio DECIMAL(12, 4)
    );

    INSERT INTO tmp_venta_detalles (
        id, producto_id, lote_id, cantidad, precio_unitario, descuento, subtotal_linea, costo_promedio
    )
    SELECT
        UUID(),
        jt.producto_id,
        NULLIF(TRIM(jt.lote_id), ''),
        jt.cantidad,
        COALESCE(jt.precio_unitario, p.precio_venta_base),
        COALESCE(jt.descuento, 0.00),
        ROUND((jt.cantidad * COALESCE(jt.precio_unitario, p.precio_venta_base)) - COALESCE(jt.descuento, 0.00), 2),
        COALESCE(p.costo_promedio, 0.0000)
    FROM JSON_TABLE(
        p_detalles_json,
        '$[*]' COLUMNS (
            producto_id CHAR(36) PATH '$.productoId',
            lote_id CHAR(36) PATH '$.loteId',
            cantidad INT PATH '$.cantidad',
            precio_unitario DECIMAL(12, 2) PATH '$.precioUnitario',
            descuento DECIMAL(12, 2) PATH '$.descuento'
        )
    ) AS jt
    INNER JOIN producto p ON p.id = jt.producto_id AND p.negocio_id = p_negocio_id AND p.deleted_at IS NULL AND p.activo = 1;

    IF (SELECT COUNT(*) FROM tmp_venta_detalles) <> JSON_LENGTH(p_detalles_json) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Uno o más productos del detalle no existen, están inactivos o pertenecen a otro negocio';
    END IF;

    IF EXISTS (SELECT 1 FROM tmp_venta_detalles WHERE cantidad IS NULL OR cantidad <= 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La cantidad de cada producto en la venta debe ser mayor a cero';
    END IF;

    IF EXISTS (SELECT 1 FROM tmp_venta_detalles WHERE descuento < 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El descuento de línea no puede ser negativo';
    END IF;

    IF EXISTS (SELECT 1 FROM tmp_venta_detalles WHERE subtotal_linea < 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El descuento de línea no puede superar el subtotal del producto vendido';
    END IF;

    -- 5. Calcular totales monetarios
    SELECT COALESCE(SUM(subtotal_linea), 0.00) INTO v_subtotal
      FROM tmp_venta_detalles;

    SET v_descuento_global = COALESCE(p_descuento_global, 0.00);
    IF v_descuento_global < 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El descuento global no puede ser negativo';
    END IF;

    IF v_descuento_global > v_subtotal THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El descuento global supera el subtotal de la venta';
    END IF;

    SET v_base_imponible = ROUND(v_subtotal - v_descuento_global, 2);
    SET v_tasa_impuesto = GREATEST(0.0000, COALESCE(p_tasa_impuesto, 0.0000));
    SET v_impuesto = ROUND(v_base_imponible * v_tasa_impuesto, 2);
    SET v_total = ROUND(v_base_imponible + v_impuesto, 2);

    -- 6. Procesar y cargar pagos desde JSON en tabla temporal
    DROP TEMPORARY TABLE IF EXISTS tmp_venta_pagos;
    CREATE TEMPORARY TABLE tmp_venta_pagos (
        id CHAR(36),
        metodo_pago_id CHAR(36),
        monto DECIMAL(12, 2),
        referencia VARCHAR(100)
    );

    INSERT INTO tmp_venta_pagos (id, metodo_pago_id, monto, referencia)
    SELECT
        UUID(),
        jt.metodo_pago_id,
        jt.monto,
        NULLIF(TRIM(jt.referencia), '')
    FROM JSON_TABLE(
        p_pagos_json,
        '$[*]' COLUMNS (
            metodo_pago_id CHAR(36) PATH '$.metodoPagoId',
            monto DECIMAL(12, 2) PATH '$.monto',
            referencia VARCHAR(100) PATH '$.referencia'
        )
    ) AS jt;

    IF EXISTS (SELECT 1 FROM tmp_venta_pagos WHERE monto IS NULL OR monto <= 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cada pago registrado debe tener un monto mayor a cero';
    END IF;

    IF EXISTS (
        SELECT 1 FROM tmp_venta_pagos tp
        LEFT JOIN metodo_pago mp ON mp.id = tp.metodo_pago_id AND mp.activo = 1
        WHERE mp.id IS NULL
    ) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Uno o más métodos de pago seleccionados no existen o están inactivos';
    END IF;

    SELECT COALESCE(SUM(monto), 0.00) INTO v_total_pagado
      FROM tmp_venta_pagos;

    IF (v_total_pagado + 0.01) < v_total THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El monto total pagado es menor al total liquidado de la venta';
    END IF;

    -- 7. Crear el movimiento de inventario (SALIDA_VENTA)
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
        p_negocio_id,
        p_sucursal_id,
        p_almacen_id,
        NULL,
        NULL,
        p_usuario_id,
        'SALIDA_VENTA',
        'BORRADOR',
        CONCAT('Venta ', v_num_comp),
        NULL,
        CURRENT_TIMESTAMP
    );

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
        id,
        v_movimiento_id,
        producto_id,
        lote_id,
        cantidad,
        costo_promedio,
        0.0000
    FROM tmp_venta_detalles;

    -- 8. Completar movimiento
    CALL sp_completar_movimiento(v_movimiento_id, p_negocio_id, 0, v_filas_mov);

    -- 9. Insertar cabecera de la venta
    SET v_venta_id = UUID();

    INSERT INTO venta (
        id,
        negocio_id,
        sucursal_id,
        almacen_despacho_id,
        movimiento_id,
        usuario_id,
        numero_comprobante,
        subtotal,
        descuento_global,
        impuesto,
        total,
        estado,
        fecha_venta
    ) VALUES (
        v_venta_id,
        p_negocio_id,
        p_sucursal_id,
        p_almacen_id,
        v_movimiento_id,
        p_usuario_id,
        v_num_comp,
        v_subtotal,
        v_descuento_global,
        v_impuesto,
        v_total,
        'EMITIDA',
        CURRENT_TIMESTAMP
    );

    -- 10. Insertar detalle_venta tomando los lotes resueltos por FEFO desde detalle_movimiento
    INSERT INTO detalle_venta (
        id,
        venta_id,
        producto_id,
        lote_id,
        cantidad,
        precio_unitario,
        descuento,
        subtotal_linea
    )
    SELECT
        UUID(),
        v_venta_id,
        dm.producto_id,
        dm.lote_id,
        dm.cantidad,
        tvd.precio_unitario,
        tvd.descuento,
        tvd.subtotal_linea
    FROM detalle_movimiento dm
    INNER JOIN tmp_venta_detalles tvd ON tvd.id = dm.id
    WHERE dm.movimiento_id = v_movimiento_id;

    -- 11. Insertar pagos de la venta
    INSERT INTO pago_venta (
        id,
        venta_id,
        metodo_pago_id,
        monto,
        referencia,
        fecha_pago
    )
    SELECT
        id,
        v_venta_id,
        metodo_pago_id,
        monto,
        referencia,
        CURRENT_TIMESTAMP
    FROM tmp_venta_pagos;

    DROP TEMPORARY TABLE IF EXISTS tmp_venta_detalles;
    DROP TEMPORARY TABLE IF EXISTS tmp_venta_pagos;

    COMMIT;

    SET p_venta_id = v_venta_id;
    SET p_numero_comprobante_final = v_num_comp;
    SET p_movimiento_id = v_movimiento_id;
    SET p_total_final = v_total;

END sp_block$$

DELIMITER ;
