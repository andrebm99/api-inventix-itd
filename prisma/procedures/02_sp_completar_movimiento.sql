DROP PROCEDURE IF EXISTS `sp_completar_movimiento`;

DELIMITER $$

CREATE PROCEDURE `sp_completar_movimiento`(
    IN p_movimiento_id CHAR(36),
    IN p_negocio_id CHAR(36),
    IN p_allow_negative TINYINT(1),
    OUT p_filas_procesadas INT
)
sp_block: BEGIN
    DECLARE v_tipo VARCHAR(30) DEFAULT NULL;
    DECLARE v_estado VARCHAR(20) DEFAULT NULL;
    DECLARE v_almacen_origen_id CHAR(36) DEFAULT NULL;
    DECLARE v_almacen_destino_id CHAR(36) DEFAULT NULL;
    DECLARE v_allow_negative TINYINT(1) DEFAULT 0;
    DECLARE v_cant_detalles INT DEFAULT 0;

    -- Handler transaccional: ante cualquier error SQL o SIGNAL, revierte todo
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    -- 1. Validaciones básicas de parámetros
    IF p_movimiento_id IS NULL OR TRIM(p_movimiento_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del movimiento no puede ser nulo o vacío';
    END IF;

    IF p_negocio_id IS NULL OR TRIM(p_negocio_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio no puede ser nulo o vacío';
    END IF;

    -- Determinar política de stock negativo del negocio si no viene explícita
    IF p_allow_negative IS NULL THEN
        SELECT COALESCE(permite_stock_negativo, 0) INTO v_allow_negative
          FROM configuracion_negocio
         WHERE negocio_id = p_negocio_id
         LIMIT 1;
    ELSE
        SET v_allow_negative = p_allow_negative;
    END IF;

    -- 2. Buscar y bloquear el movimiento con FOR UPDATE
    SELECT tipo, estado, almacen_origen_id, almacen_destino_id
      INTO v_tipo, v_estado, v_almacen_origen_id, v_almacen_destino_id
      FROM movimiento
     WHERE id = p_movimiento_id
       AND negocio_id = p_negocio_id
     LIMIT 1
     FOR UPDATE;

    IF v_estado IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El movimiento especificado no existe o no pertenece al negocio';
    END IF;

    IF v_estado NOT IN ('BORRADOR', 'APROBADO') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Solo se pueden completar movimientos en estado BORRADOR o APROBADO';
    END IF;

    -- 3. Validar coherencia estructural según el tipo de movimiento
    CASE
        WHEN v_tipo = 'ENTRADA_COMPRA' THEN
            IF v_almacen_destino_id IS NULL OR v_almacen_origen_id IS NOT NULL THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'ENTRADA_COMPRA requiere únicamente almacén de destino';
            END IF;
        WHEN v_tipo = 'TRASLADO_INTERNO' THEN
            IF v_almacen_origen_id IS NULL OR v_almacen_destino_id IS NULL THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'TRASLADO_INTERNO requiere almacén de origen y almacén de destino';
            END IF;
            IF v_almacen_origen_id = v_almacen_destino_id THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El almacén de origen y destino no pueden ser el mismo';
            END IF;
        WHEN v_tipo = 'SALIDA_VENTA' THEN
            IF v_almacen_origen_id IS NULL OR v_almacen_destino_id IS NOT NULL THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El movimiento de salida por venta requiere únicamente almacén de origen';
            END IF;
        WHEN v_tipo = 'SALIDA_MERMA' THEN
            IF v_almacen_origen_id IS NULL THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El movimiento de salida por merma requiere al menos almacén de origen';
            END IF;
        WHEN v_tipo = 'AJUSTE_INVENTARIO' THEN
            IF (v_almacen_origen_id IS NULL AND v_almacen_destino_id IS NULL)
               OR (v_almacen_origen_id IS NOT NULL AND v_almacen_destino_id IS NOT NULL) THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'AJUSTE_INVENTARIO requiere exactamente un almacén (origen para salida o destino para entrada)';
            END IF;
        ELSE
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Tipo de movimiento no soportado';
    END CASE;

    -- 4. Validar que contenga líneas de detalle
    SELECT COUNT(*) INTO v_cant_detalles
      FROM detalle_movimiento
     WHERE movimiento_id = p_movimiento_id;

    IF v_cant_detalles = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El movimiento no contiene líneas de detalle para procesar';
    END IF;

    -- 5. Procesar líneas de detalle mediante cursor
    BEGIN
        DECLARE v_done INT DEFAULT FALSE;
        DECLARE v_det_id CHAR(36);
        DECLARE v_det_prod_id CHAR(36);
        DECLARE v_det_lote_id CHAR(36);
        DECLARE v_det_cantidad INT;
        DECLARE v_det_costo_unitario DECIMAL(12, 4);
        DECLARE v_det_descuento_unitario DECIMAL(12, 4);
        DECLARE v_resolved_lote_id CHAR(36);
        DECLARE v_maneja_lotes TINYINT(1) DEFAULT 0;

        DECLARE v_stock_agg INT DEFAULT 0;
        DECLARE v_costo_prom_actual DECIMAL(12, 4) DEFAULT 0.0000;
        DECLARE v_costo_neto DECIMAL(12, 4) DEFAULT 0.0000;
        DECLARE v_total_stock INT DEFAULT 0;
        DECLARE v_nuevo_costo_prom DECIMAL(12, 4) DEFAULT 0.0000;

        DECLARE v_dummy_final_qty INT DEFAULT 0;
        DECLARE v_dummy_stock_id CHAR(36) DEFAULT NULL;
        DECLARE v_contador INT DEFAULT 0;

        DECLARE cur_detalles CURSOR FOR
            SELECT id, producto_id, lote_id, cantidad, costo_unitario, descuento_unitario
              FROM detalle_movimiento
             WHERE movimiento_id = p_movimiento_id;

        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = TRUE;

        OPEN cur_detalles;

        det_loop: LOOP
            FETCH cur_detalles INTO
                v_det_id,
                v_det_prod_id,
                v_det_lote_id,
                v_det_cantidad,
                v_det_costo_unitario,
                v_det_descuento_unitario;

            IF v_done THEN
                LEAVE det_loop;
            END IF;

            IF v_det_cantidad IS NULL OR v_det_cantidad <= 0 THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La cantidad en el detalle del movimiento debe ser mayor a cero';
            END IF;

            -- Bloquear fila de producto (serializa costeo promedio y lee maneja_lotes)
            SELECT COALESCE(costo_promedio, 0.0000), COALESCE(maneja_lotes, 0)
              INTO v_costo_prom_actual, v_maneja_lotes
              FROM producto
             WHERE id = v_det_prod_id
               AND negocio_id = p_negocio_id
             LIMIT 1
             FOR UPDATE;

            -- Reiniciar explícitamente el lote resuelto en cada iteración
            SET v_resolved_lote_id = NULLIF(TRIM(v_det_lote_id), '');

            -- Si no se indicó un lote, resolver por FEFO cualquier existencia lotificada.
            -- También cubre productos con lotes físicos aunque maneja_lotes sea falso.
            IF v_resolved_lote_id IS NULL AND v_almacen_origen_id IS NOT NULL THEN
                SET v_resolved_lote_id = (
                    SELECT sa.lote_id
                      FROM stock_almacen sa
                      INNER JOIN producto_lote pl ON pl.id = sa.lote_id
                     WHERE sa.almacen_id = v_almacen_origen_id
                       AND sa.producto_id = v_det_prod_id
                       AND (sa.cantidad_actual - sa.cantidad_reservada) >= v_det_cantidad
                       AND (
                           (v_tipo = 'SALIDA_MERMA' AND pl.estado IN ('DISPONIBLE', 'POR_VENCER', 'VENCIDO', 'CUARENTENA'))
                           OR (v_tipo <> 'SALIDA_MERMA' AND pl.estado IN ('DISPONIBLE', 'POR_VENCER'))
                       )
                     ORDER BY pl.fecha_vencimiento ASC, (sa.cantidad_actual - sa.cantidad_reservada) DESC
                     LIMIT 1
                );

                -- Persistir el lote resuelto en el detalle para trazabilidad en kárdex
                IF v_resolved_lote_id IS NOT NULL THEN
                    UPDATE detalle_movimiento
                       SET lote_id = v_resolved_lote_id
                     WHERE id = v_det_id;
                END IF;
            END IF;

            -- A) Si es ENTRADA_COMPRA, recalcular Costo Promedio Ponderado
            IF v_tipo = 'ENTRADA_COMPRA' THEN
                SELECT COALESCE(SUM(cantidad_actual), 0) INTO v_stock_agg
                  FROM stock_almacen
                 WHERE producto_id = v_det_prod_id;

                SET v_stock_agg = GREATEST(0, v_stock_agg);
                SET v_costo_neto = GREATEST(0.0000, v_det_costo_unitario - v_det_descuento_unitario);
                SET v_total_stock = v_stock_agg + v_det_cantidad;

                IF v_total_stock > 0 THEN
                    SET v_nuevo_costo_prom = ((v_stock_agg * v_costo_prom_actual) + (v_det_cantidad * v_costo_neto)) / v_total_stock;
                ELSE
                    SET v_nuevo_costo_prom = v_costo_neto;
                END IF;

                UPDATE producto
                   SET costo_promedio = ROUND(v_nuevo_costo_prom, 4),
                       updated_at = CURRENT_TIMESTAMP
                 WHERE id = v_det_prod_id;
            END IF;

            -- B) Salida de existencias del almacén de origen (si aplica)
            IF v_almacen_origen_id IS NOT NULL THEN
                CALL sp_ajustar_stock_almacen(
                    v_almacen_origen_id,
                    v_det_prod_id,
                    v_resolved_lote_id,
                    -v_det_cantidad,
                    CASE WHEN v_tipo = 'SALIDA_MERMA' THEN 2 ELSE v_allow_negative END,
                    v_dummy_final_qty,
                    v_dummy_stock_id
                );
            END IF;

            -- C) Entrada de existencias al almacén de destino (si aplica)
            IF v_almacen_destino_id IS NOT NULL THEN
                CALL sp_ajustar_stock_almacen(
                    v_almacen_destino_id,
                    v_det_prod_id,
                    v_resolved_lote_id,
                    v_det_cantidad,
                    1,
                    v_dummy_final_qty,
                    v_dummy_stock_id
                );
            END IF;

            SET v_contador = v_contador + 1;
            SET v_done = FALSE;
        END LOOP;

        CLOSE cur_detalles;
        SET p_filas_procesadas = v_contador;
    END;

    -- 6. Actualizar estado del movimiento a COMPLETADO
    UPDATE movimiento
       SET estado = 'COMPLETADO',
           fecha_aplicacion = CURRENT_TIMESTAMP
     WHERE id = p_movimiento_id;

END sp_block$$

DELIMITER ;
