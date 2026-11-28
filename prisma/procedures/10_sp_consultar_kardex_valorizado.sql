USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_consultar_kardex_valorizado`;

DELIMITER $$

CREATE PROCEDURE `sp_consultar_kardex_valorizado`(
    IN p_negocio_id CHAR(36),
    IN p_producto_id CHAR(36),
    IN p_almacen_id CHAR(36),
    IN p_fecha_desde DATETIME,
    IN p_fecha_hasta DATETIME
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_producto_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_fecha_desde DATETIME;
    DECLARE v_fecha_hasta DATETIME;

    DECLARE v_prod_valido INT DEFAULT 0;
    DECLARE v_almacen_valido INT DEFAULT 0;

    DECLARE v_done INT DEFAULT FALSE;
    DECLARE v_mov_id CHAR(36);
    DECLARE v_mov_fecha DATETIME;
    DECLARE v_mov_tipo VARCHAR(50);
    DECLARE v_mov_motivo VARCHAR(255);
    DECLARE v_mov_codigo_trf VARCHAR(50);
    DECLARE v_mov_sucursal VARCHAR(120);
    DECLARE v_mov_origen_id CHAR(36);
    DECLARE v_mov_origen_nombre VARCHAR(120);
    DECLARE v_mov_destino_id CHAR(36);
    DECLARE v_mov_destino_nombre VARCHAR(120);
    DECLARE v_mov_proveedor VARCHAR(150);
    DECLARE v_mov_lote VARCHAR(60);
    DECLARE v_mov_vencimiento DATE;
    DECLARE v_mov_cant INT;
    DECLARE v_mov_costo DECIMAL(12, 4);
    DECLARE v_mov_descuento DECIMAL(12, 4);

    DECLARE v_running_stock INT DEFAULT 0;
    DECLARE v_running_costo DECIMAL(12, 4) DEFAULT 0.0000;
    DECLARE v_running_valor DECIMAL(14, 4) DEFAULT 0.0000;

    DECLARE v_ent_cant INT DEFAULT 0;
    DECLARE v_ent_costo DECIMAL(12, 4) DEFAULT 0.0000;
    DECLARE v_ent_total DECIMAL(14, 4) DEFAULT 0.0000;

    DECLARE v_sal_cant INT DEFAULT 0;
    DECLARE v_sal_costo DECIMAL(12, 4) DEFAULT 0.0000;
    DECLARE v_sal_total DECIMAL(14, 4) DEFAULT 0.0000;

    DECLARE v_nuevo_stock INT DEFAULT 0;
    DECLARE v_nuevo_valor DECIMAL(14, 4) DEFAULT 0.0000;

    DECLARE v_fila_contador INT DEFAULT 0;
    DECLARE v_saldo_inicial_insertado TINYINT(1) DEFAULT 0;

    -- Handler para liberar tablas temporales y propagar excepciones
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        DROP TEMPORARY TABLE IF EXISTS tmp_kardex_movs;
        DROP TEMPORARY TABLE IF EXISTS tmp_kardex_resultado;
        RESIGNAL;
    END;

    -- 1. Sanitización de parámetros
    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_producto_id = NULLIF(TRIM(p_producto_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_fecha_desde = p_fecha_desde;
    SET v_fecha_hasta = p_fecha_hasta;

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar el kárdex';
    END IF;

    IF v_producto_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del producto es requerido para consultar el kárdex';
    END IF;

    IF v_fecha_desde IS NOT NULL AND v_fecha_hasta IS NOT NULL AND v_fecha_desde > v_fecha_hasta THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La fecha inicial no puede ser mayor que la fecha final';
    END IF;

    -- Si fecha_hasta viene a medianoche exacta (00:00:00), cubrir todo ese día
    IF v_fecha_hasta IS NOT NULL AND TIME(v_fecha_hasta) = '00:00:00' THEN
        SET v_fecha_hasta = TIMESTAMP(DATE(v_fecha_hasta), '23:59:59');
    END IF;

    -- 2. Validar producto perteneciente al negocio
    SELECT COUNT(*)
      INTO v_prod_valido
      FROM producto p
     WHERE p.id = v_producto_id
       AND p.negocio_id = v_negocio_id
       AND p.deleted_at IS NULL;

    IF v_prod_valido = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El producto no existe o no pertenece al negocio especificado';
    END IF;

    -- 3. Validar almacén opcional perteneciente al negocio
    IF v_almacen_id IS NOT NULL THEN
        SELECT COUNT(*)
          INTO v_almacen_valido
          FROM almacen a
          INNER JOIN sucursal s ON s.id = a.sucursal_id
         WHERE a.id = v_almacen_id
           AND s.negocio_id = v_negocio_id
           AND a.deleted_at IS NULL;

        IF v_almacen_valido = 0 THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El almacén especificado no existe o no pertenece al negocio';
        END IF;
    END IF;

    -- 4. Tablas temporales de trabajo y salida
    DROP TEMPORARY TABLE IF EXISTS tmp_kardex_movs;
    CREATE TEMPORARY TABLE tmp_kardex_movs (
        secuencia INT AUTO_INCREMENT PRIMARY KEY,
        movimiento_id CHAR(36) NOT NULL,
        fecha DATETIME NOT NULL,
        tipo VARCHAR(50) NOT NULL,
        motivo VARCHAR(255) NULL,
        codigo_transferencia VARCHAR(50) NULL,
        sucursal_nombre VARCHAR(120) NULL,
        almacen_origen_id CHAR(36) NULL,
        almacen_origen_nombre VARCHAR(120) NULL,
        almacen_destino_id CHAR(36) NULL,
        almacen_destino_nombre VARCHAR(120) NULL,
        proveedor_nombre VARCHAR(150) NULL,
        lote_codigo VARCHAR(60) NULL,
        lote_vencimiento DATE NULL,
        cantidad INT NOT NULL,
        costo_unitario DECIMAL(12, 4) NOT NULL,
        descuento_unitario DECIMAL(12, 4) NOT NULL
    ) ENGINE=InnoDB;

    DROP TEMPORARY TABLE IF EXISTS tmp_kardex_resultado;
    CREATE TEMPORARY TABLE tmp_kardex_resultado (
        fila_nro INT PRIMARY KEY,
        movimiento_id CHAR(36) NULL,
        fecha DATETIME NOT NULL,
        tipo VARCHAR(50) NOT NULL,
        concepto VARCHAR(255) NOT NULL,
        codigo_transferencia VARCHAR(50) NULL,
        sucursal VARCHAR(120) NULL,
        almacen_origen VARCHAR(120) NULL,
        almacen_destino VARCHAR(120) NULL,
        proveedor VARCHAR(150) NULL,
        lote VARCHAR(60) NULL,
        lote_vencimiento DATE NULL,
        entrada_cantidad INT NOT NULL DEFAULT 0,
        entrada_costo_unitario DECIMAL(12, 4) NOT NULL DEFAULT 0.0000,
        entrada_total DECIMAL(14, 4) NOT NULL DEFAULT 0.0000,
        salida_cantidad INT NOT NULL DEFAULT 0,
        salida_costo_unitario DECIMAL(12, 4) NOT NULL DEFAULT 0.0000,
        salida_total DECIMAL(14, 4) NOT NULL DEFAULT 0.0000,
        saldo_cantidad INT NOT NULL DEFAULT 0,
        saldo_costo_promedio DECIMAL(12, 4) NOT NULL DEFAULT 0.0000,
        saldo_total DECIMAL(14, 4) NOT NULL DEFAULT 0.0000,
        es_saldo_inicial TINYINT(1) NOT NULL DEFAULT 0
    ) ENGINE=InnoDB;

    -- 5. Cargar movimientos físicamente aplicados al inventario
    INSERT INTO tmp_kardex_movs (
        movimiento_id,
        fecha,
        tipo,
        motivo,
        codigo_transferencia,
        sucursal_nombre,
        almacen_origen_id,
        almacen_origen_nombre,
        almacen_destino_id,
        almacen_destino_nombre,
        proveedor_nombre,
        lote_codigo,
        lote_vencimiento,
        cantidad,
        costo_unitario,
        descuento_unitario
    )
    SELECT
        m.id,
        COALESCE(m.fecha_aplicacion, m.fecha_registro) AS fecha,
        m.tipo,
        m.motivo,
        m.codigo_transferencia,
        s.nombre AS sucursal_nombre,
        m.almacen_origen_id,
        ao.nombre AS almacen_origen_nombre,
        m.almacen_destino_id,
        ad.nombre AS almacen_destino_nombre,
        prv.razon_social AS proveedor_nombre,
        pl.codigo_lote AS lote_codigo,
        pl.fecha_vencimiento AS lote_vencimiento,
        dm.cantidad,
        dm.costo_unitario,
        dm.descuento_unitario
    FROM movimiento m
    INNER JOIN detalle_movimiento dm ON dm.movimiento_id = m.id
    INNER JOIN sucursal s ON s.id = m.sucursal_id
    LEFT JOIN almacen ao ON ao.id = m.almacen_origen_id
    LEFT JOIN almacen ad ON ad.id = m.almacen_destino_id
    LEFT JOIN proveedor prv ON prv.id = m.proveedor_id
    LEFT JOIN producto_lote pl ON pl.id = dm.lote_id
    WHERE m.negocio_id = v_negocio_id
      AND m.fecha_aplicacion IS NOT NULL
      AND dm.producto_id = v_producto_id
      AND (
          v_almacen_id IS NULL
          OR m.almacen_origen_id = v_almacen_id
          OR m.almacen_destino_id = v_almacen_id
      )
      AND (v_fecha_hasta IS NULL OR COALESCE(m.fecha_aplicacion, m.fecha_registro) <= v_fecha_hasta)
    ORDER BY COALESCE(m.fecha_aplicacion, m.fecha_registro) ASC, m.fecha_registro ASC, dm.id ASC;

    -- 6. Calcular saldos móviles y generar filas
    BEGIN
        DECLARE cur_kardex CURSOR FOR
            SELECT
                movimiento_id,
                fecha,
                tipo,
                motivo,
                codigo_transferencia,
                sucursal_nombre,
                almacen_origen_id,
                almacen_origen_nombre,
                almacen_destino_id,
                almacen_destino_nombre,
                proveedor_nombre,
                lote_codigo,
                lote_vencimiento,
                cantidad,
                costo_unitario,
                descuento_unitario
            FROM tmp_kardex_movs
            ORDER BY secuencia ASC;

        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = TRUE;

        OPEN cur_kardex;

        kardex_loop: LOOP
            FETCH cur_kardex INTO
                v_mov_id,
                v_mov_fecha,
                v_mov_tipo,
                v_mov_motivo,
                v_mov_codigo_trf,
                v_mov_sucursal,
                v_mov_origen_id,
                v_mov_origen_nombre,
                v_mov_destino_id,
                v_mov_destino_nombre,
                v_mov_proveedor,
                v_mov_lote,
                v_mov_vencimiento,
                v_mov_cant,
                v_mov_costo,
                v_mov_descuento;

            IF v_done THEN
                LEAVE kardex_loop;
            END IF;

            -- Si llegamos al primer movimiento dentro de [v_fecha_desde, v_fecha_hasta] y aún no se insertó el Saldo Inicial
            IF v_fecha_desde IS NOT NULL AND v_saldo_inicial_insertado = 0 AND v_mov_fecha >= v_fecha_desde THEN
                INSERT INTO tmp_kardex_resultado (
                    fila_nro, movimiento_id, fecha, tipo, concepto,
                    codigo_transferencia, sucursal, almacen_origen, almacen_destino,
                    proveedor, lote, lote_vencimiento,
                    entrada_cantidad, entrada_costo_unitario, entrada_total,
                    salida_cantidad, salida_costo_unitario, salida_total,
                    saldo_cantidad, saldo_costo_promedio, saldo_total, es_saldo_inicial
                ) VALUES (
                    0, NULL, v_fecha_desde, 'SALDO_INICIAL', 'SALDO ANTERIOR AL PERÍODO CONSULTADO',
                    NULL, NULL, NULL, NULL,
                    NULL, NULL, NULL,
                    0, 0.0000, 0.0000,
                    0, 0.0000, 0.0000,
                    v_running_stock, v_running_costo, ROUND(v_running_valor, 4), 1
                );
                SET v_saldo_inicial_insertado = 1;
            END IF;

            SET v_ent_cant = 0;
            SET v_ent_costo = 0.0000;
            SET v_ent_total = 0.0000;
            SET v_sal_cant = 0;
            SET v_sal_costo = 0.0000;
            SET v_sal_total = 0.0000;

            IF v_almacen_id IS NOT NULL THEN
                -- Vista por almacén específico
                IF v_mov_destino_id = v_almacen_id THEN
                    SET v_ent_cant = v_mov_cant;
                    IF v_mov_tipo = 'ENTRADA_COMPRA' THEN
                        SET v_ent_costo = GREATEST(0.0000, v_mov_costo - COALESCE(v_mov_descuento, 0.0000));
                    ELSE
                        SET v_ent_costo = IF(
                            v_running_costo > 0,
                            v_running_costo,
                            GREATEST(0.0000, v_mov_costo - COALESCE(v_mov_descuento, 0.0000))
                        );
                    END IF;
                    SET v_ent_total = ROUND(v_ent_cant * v_ent_costo, 4);

                    SET v_nuevo_stock = v_running_stock + v_ent_cant;
                    SET v_nuevo_valor = ROUND(v_running_valor + v_ent_total, 4);
                    SET v_running_costo = IF(v_nuevo_stock > 0, ROUND(v_nuevo_valor / v_nuevo_stock, 4), v_ent_costo);
                    SET v_running_stock = v_nuevo_stock;
                    SET v_running_valor = ROUND(v_running_stock * v_running_costo, 4);

                ELSEIF v_mov_origen_id = v_almacen_id THEN
                    SET v_sal_cant = v_mov_cant;
                    SET v_sal_costo = v_running_costo;
                    SET v_sal_total = ROUND(v_sal_cant * v_sal_costo, 4);

                    SET v_running_stock = GREATEST(0, v_running_stock - v_sal_cant);
                    SET v_running_valor = ROUND(v_running_stock * v_running_costo, 4);
                END IF;
            ELSE
                -- Vista consolidada de todo el negocio
                -- 1. Es Entrada si es ENTRADA_COMPRA o si tiene destino sin origen (ej. reversión de venta, ajuste de ingreso)
                IF v_mov_tipo = 'ENTRADA_COMPRA'
                   OR (v_mov_destino_id IS NOT NULL AND v_mov_origen_id IS NULL) THEN
                    SET v_ent_cant = v_mov_cant;
                    SET v_ent_costo = IF(
                        v_mov_tipo = 'ENTRADA_COMPRA',
                        GREATEST(0.0000, v_mov_costo - COALESCE(v_mov_descuento, 0.0000)),
                        IF(v_running_costo > 0, v_running_costo, GREATEST(0.0000, v_mov_costo - COALESCE(v_mov_descuento, 0.0000)))
                    );
                    SET v_ent_total = ROUND(v_ent_cant * v_ent_costo, 4);

                    SET v_nuevo_stock = v_running_stock + v_ent_cant;
                    SET v_nuevo_valor = ROUND(v_running_valor + v_ent_total, 4);
                    SET v_running_costo = IF(v_nuevo_stock > 0, ROUND(v_nuevo_valor / v_nuevo_stock, 4), v_ent_costo);
                    SET v_running_stock = v_nuevo_stock;
                    SET v_running_valor = ROUND(v_running_stock * v_running_costo, 4);

                -- 2. Es Salida si tiene origen sin destino (ej. venta, merma por descarte, ajuste de egreso)
                ELSEIF (v_mov_origen_id IS NOT NULL AND v_mov_destino_id IS NULL) THEN
                    SET v_sal_cant = v_mov_cant;
                    SET v_sal_costo = v_running_costo;
                    SET v_sal_total = ROUND(v_sal_cant * v_sal_costo, 4);

                    SET v_running_stock = GREATEST(0, v_running_stock - v_sal_cant);
                    SET v_running_valor = ROUND(v_running_stock * v_running_costo, 4);

                -- 3. Es Traslado interno entre almacenes del negocio: neutro global
                ELSEIF v_mov_tipo = 'TRASLADO_INTERNO' OR (v_mov_origen_id IS NOT NULL AND v_mov_destino_id IS NOT NULL) THEN
                    SET v_ent_cant = v_mov_cant;
                    SET v_ent_costo = v_running_costo;
                    SET v_ent_total = ROUND(v_ent_cant * v_ent_costo, 4);
                    SET v_sal_cant = v_mov_cant;
                    SET v_sal_costo = v_running_costo;
                    SET v_sal_total = ROUND(v_sal_cant * v_sal_costo, 4);
                END IF;
            END IF;

            -- Si el movimiento es anterior a v_fecha_desde, solo acumula saldo inicial
            IF v_fecha_desde IS NOT NULL AND v_mov_fecha < v_fecha_desde THEN
                ITERATE kardex_loop;
            END IF;

            SET v_fila_contador = v_fila_contador + 1;

            INSERT INTO tmp_kardex_resultado (
                fila_nro, movimiento_id, fecha, tipo, concepto,
                codigo_transferencia, sucursal, almacen_origen, almacen_destino,
                proveedor, lote, lote_vencimiento,
                entrada_cantidad, entrada_costo_unitario, entrada_total,
                salida_cantidad, salida_costo_unitario, salida_total,
                saldo_cantidad, saldo_costo_promedio, saldo_total, es_saldo_inicial
            ) VALUES (
                v_fila_contador,
                v_mov_id,
                v_mov_fecha,
                v_mov_tipo,
                COALESCE(v_mov_motivo, v_mov_tipo),
                v_mov_codigo_trf,
                v_mov_sucursal,
                v_mov_origen_nombre,
                v_mov_destino_nombre,
                v_mov_proveedor,
                v_mov_lote,
                v_mov_vencimiento,
                v_ent_cant,
                v_ent_costo,
                v_ent_total,
                v_sal_cant,
                v_sal_costo,
                v_sal_total,
                v_running_stock,
                v_running_costo,
                ROUND(v_running_valor, 4),
                0
            );
        END LOOP kardex_loop;

        CLOSE cur_kardex;
    END;

    -- Si había fecha_desde y no hubo movimientos en el rango (o todos fueron anteriores), emitir Saldo Inicial
    IF v_fecha_desde IS NOT NULL AND v_saldo_inicial_insertado = 0 THEN
        INSERT INTO tmp_kardex_resultado (
            fila_nro, movimiento_id, fecha, tipo, concepto,
            codigo_transferencia, sucursal, almacen_origen, almacen_destino,
            proveedor, lote, lote_vencimiento,
            entrada_cantidad, entrada_costo_unitario, entrada_total,
            salida_cantidad, salida_costo_unitario, salida_total,
            saldo_cantidad, saldo_costo_promedio, saldo_total, es_saldo_inicial
        ) VALUES (
            0, NULL, v_fecha_desde, 'SALDO_INICIAL', 'SALDO ANTERIOR AL PERÍODO CONSULTADO',
            NULL, NULL, NULL, NULL,
            NULL, NULL, NULL,
            0, 0.0000, 0.0000,
            0, 0.0000, 0.0000,
            v_running_stock, v_running_costo, ROUND(v_running_valor, 4), 1
        );
    END IF;

    -- 7. Resultado final
    SELECT
        r.fila_nro,
        r.movimiento_id,
        DATE_FORMAT(r.fecha, '%Y-%m-%d %H:%i:%s') AS fecha,
        r.tipo,
        r.concepto,
        r.codigo_transferencia,
        r.sucursal,
        r.almacen_origen,
        r.almacen_destino,
        r.proveedor,
        r.lote,
        DATE_FORMAT(r.lote_vencimiento, '%Y-%m-%d') AS lote_vencimiento,
        r.entrada_cantidad,
        r.entrada_costo_unitario,
        r.entrada_total,
        r.salida_cantidad,
        r.salida_costo_unitario,
        r.salida_total,
        r.saldo_cantidad,
        r.saldo_costo_promedio,
        r.saldo_total,
        r.es_saldo_inicial
    FROM tmp_kardex_resultado r
    ORDER BY r.fila_nro ASC;

    DROP TEMPORARY TABLE IF EXISTS tmp_kardex_movs;
    DROP TEMPORARY TABLE IF EXISTS tmp_kardex_resultado;

END sp_block$$

DELIMITER ;
