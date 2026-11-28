-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_anular_venta
-- DESCRIPCIÓN: Anula atómicamente un comprobante de venta emitido:
--   1. Valida pertenencia activa del usuario al negocio (usuario_negocio).
--   2. Valida que la venta exista y pertenezca al negocio.
--   3. Valida que el estado actual no sea ANULADA.
--   4. Valida la regla fiscal/comercial de máximo 24 horas de antigüedad.
--   5. Exige justificación explícita de anulación (mínimo 30 caracteres).
--   6. Crea un movimiento de inventario de reversión enlazado a la venta original.
--   7. Devuelve el stock al almacén de despacho para cada producto y lote vía sp_ajustar_stock_almacen.
--   8. Marca el movimiento original como ANULADO y la venta como ANULADA.
--   9. Garantiza transaccionalidad total (COMMIT / ROLLBACK con RESIGNAL).
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_anular_venta`;

DELIMITER $$

CREATE PROCEDURE `sp_anular_venta`(
    IN p_venta_id CHAR(36),
    IN p_negocio_id CHAR(36),
    IN p_usuario_id CHAR(36),
    IN p_motivo VARCHAR(255),
    OUT p_movimiento_reverso_id CHAR(36)
)
sp_block: BEGIN
    DECLARE v_num_comp VARCHAR(50);
    DECLARE v_estado VARCHAR(20);
    DECLARE v_fecha_venta TIMESTAMP;
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_movimiento_id CHAR(36);
    DECLARE v_sucursal_id CHAR(36);
    DECLARE v_mov_tipo VARCHAR(30);
    DECLARE v_mov_estado VARCHAR(20);
    DECLARE v_usuario_valido INT DEFAULT 0;
    DECLARE v_reverso_id CHAR(36) DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    -- 1. Validaciones básicas de parámetros
    IF p_venta_id IS NULL OR TRIM(p_venta_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID de la venta no puede ser nulo o vacío';
    END IF;

    IF p_negocio_id IS NULL OR TRIM(p_negocio_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio no puede ser nulo o vacío';
    END IF;

    IF p_usuario_id IS NULL OR TRIM(p_usuario_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del usuario que anula no puede ser nulo o vacío';
    END IF;

    IF p_motivo IS NULL OR CHAR_LENGTH(TRIM(p_motivo)) < 30 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'La justificación de anulación es obligatoria y debe tener un mínimo de 30 caracteres explicativos.';
    END IF;

    START TRANSACTION;

    -- Validar que el usuario exista y pertenezca activamente al negocio
    SELECT COUNT(*) INTO v_usuario_valido
      FROM usuario_negocio un
      INNER JOIN usuario u ON u.id = un.usuario_id AND u.activo = 1 AND u.deleted_at IS NULL
     WHERE un.negocio_id = p_negocio_id
       AND un.usuario_id = p_usuario_id
       AND un.activo = 1;

    IF v_usuario_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El usuario que ejecuta la anulación no pertenece al negocio o está inactivo';
    END IF;

    -- 2. Buscar y bloquear la venta con FOR UPDATE
    SELECT numero_comprobante, estado, fecha_venta, almacen_despacho_id, movimiento_id, sucursal_id
      INTO v_num_comp, v_estado, v_fecha_venta, v_almacen_id, v_movimiento_id, v_sucursal_id
      FROM venta
     WHERE id = p_venta_id
       AND negocio_id = p_negocio_id
     LIMIT 1
     FOR UPDATE;

    IF v_estado IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Venta no encontrada o no pertenece a este negocio';
    END IF;

    IF v_estado = 'ANULADA' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La venta ya se encuentra anulada';
    END IF;

    -- 3. Validar ventana máxima de 24 horas desde la fecha de emisión
    IF TIMESTAMPDIFF(HOUR, v_fecha_venta, CURRENT_TIMESTAMP) > 24 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Solo se pueden anular comprobantes dentro de las primeras 24 horas posteriores a su emisión.';
    END IF;

    -- 4. Reversión de inventario si la venta tiene movimiento asociado
    IF v_movimiento_id IS NOT NULL THEN
        SELECT tipo, estado
          INTO v_mov_tipo, v_mov_estado
          FROM movimiento
         WHERE id = v_movimiento_id
         LIMIT 1
         FOR UPDATE;

        IF v_mov_estado = 'COMPLETADO' THEN
            SET v_reverso_id = UUID();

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
                movimiento_reverso_id,
                fecha_registro,
                fecha_aplicacion
            ) VALUES (
                v_reverso_id,
                p_negocio_id,
                v_sucursal_id,
                NULL,
                v_almacen_id,
                NULL,
                p_usuario_id,
                v_mov_tipo,
                'COMPLETADO',
                CONCAT('REVERSIÓN (', v_num_comp, '): ', TRIM(p_motivo)),
                NULL,
                v_movimiento_id,
                CURRENT_TIMESTAMP,
                CURRENT_TIMESTAMP
            );

            BEGIN
                DECLARE v_done INT DEFAULT FALSE;
                DECLARE v_prod_id CHAR(36);
                DECLARE v_lote_id CHAR(36);
                DECLARE v_cantidad INT;
                DECLARE v_costo DECIMAL(12, 4);
                DECLARE v_desc DECIMAL(12, 4);
                DECLARE v_dummy_qty INT DEFAULT 0;
                DECLARE v_dummy_id CHAR(36) DEFAULT NULL;

                DECLARE cur_det CURSOR FOR
                    SELECT producto_id, lote_id, cantidad, costo_unitario, descuento_unitario
                      FROM detalle_movimiento
                     WHERE movimiento_id = v_movimiento_id;

                DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = TRUE;

                OPEN cur_det;

                rev_loop: LOOP
                    FETCH cur_det INTO v_prod_id, v_lote_id, v_cantidad, v_costo, v_desc;
                    IF v_done THEN
                        LEAVE rev_loop;
                    END IF;

                    INSERT INTO detalle_movimiento (
                        id,
                        movimiento_id,
                        producto_id,
                        lote_id,
                        cantidad,
                        costo_unitario,
                        descuento_unitario
                    ) VALUES (
                        UUID(),
                        v_reverso_id,
                        v_prod_id,
                        v_lote_id,
                        v_cantidad,
                        v_costo,
                        v_desc
                    );

                    CALL sp_ajustar_stock_almacen(
                        v_almacen_id,
                        v_prod_id,
                        v_lote_id,
                        v_cantidad,
                        1,
                        v_dummy_qty,
                        v_dummy_id
                    );

                    SET v_done = FALSE;
                END LOOP;

                CLOSE cur_det;
            END;

            UPDATE movimiento
               SET estado = 'ANULADO'
             WHERE id = v_movimiento_id;
        END IF;
    END IF;

    -- 5. Marcar la venta como ANULADA
    UPDATE venta
       SET estado = 'ANULADA'
     WHERE id = p_venta_id;

    COMMIT;

    SET p_movimiento_reverso_id = v_reverso_id;

END sp_block$$

DELIMITER ;
