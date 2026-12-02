-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_ajustar_stock_almacen
-- DESCRIPCIÓN: Ajusta atómicamente el stock físico de un producto en un
-- almacén con bloqueo pesimista (FOR UPDATE), validando saldo nunca
-- negativo, políticas de lote (bloqueo por vencimiento/cuarentena/agotado)
-- y generación de códigos de existencia únicos en inserción.
-- ====================================================================

DROP PROCEDURE IF EXISTS `sp_ajustar_stock_almacen`;

DELIMITER $$

CREATE PROCEDURE `sp_ajustar_stock_almacen`(
    IN p_almacen_id CHAR(36),
    IN p_producto_id CHAR(36),
    IN p_lote_id CHAR(36),
    IN p_delta INT,
    IN p_allow_negative TINYINT(1),
    OUT p_cantidad_final INT,
    OUT p_stock_id CHAR(36)
)
BEGIN
    DECLARE v_stock_id CHAR(36) DEFAULT NULL;
    DECLARE v_cantidad_actual INT DEFAULT 0;
    DECLARE v_cantidad_reservada INT DEFAULT 0;
    DECLARE v_disponible INT DEFAULT 0;
    DECLARE v_sku VARCHAR(64) DEFAULT NULL;
    DECLARE v_maneja_lotes TINYINT(1) DEFAULT 0;
    DECLARE v_lote_codigo VARCHAR(60) DEFAULT 'STD';
    DECLARE v_lote_estado VARCHAR(20) DEFAULT NULL;
    DECLARE v_codigo_existencia VARCHAR(80);
    DECLARE v_almacen_existe INT DEFAULT 0;
    DECLARE v_lote_limpio CHAR(36) DEFAULT NULL;
    DECLARE v_new_id CHAR(36);
    DECLARE v_allow_neg TINYINT(1) DEFAULT 0;

    SET v_allow_neg = COALESCE(p_allow_negative, 0);
    SET v_lote_limpio = NULLIF(TRIM(p_lote_id), '');

    -- 1. Validaciones básicas de parámetros
    IF p_almacen_id IS NULL OR TRIM(p_almacen_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del almacén no puede ser nulo o vacío';
    END IF;

    IF p_producto_id IS NULL OR TRIM(p_producto_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del producto no puede ser nulo o vacío';
    END IF;

    IF p_delta IS NULL OR p_delta = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El delta de ajuste de stock debe ser distinto de cero';
    END IF;

    -- 2. Validar existencia del almacén
    SELECT COUNT(*) INTO v_almacen_existe
      FROM almacen
     WHERE id = p_almacen_id;

    IF v_almacen_existe = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El almacén especificado no existe en el sistema';
    END IF;

    -- 3. Validar producto, obtener SKU y política de lotes
    SELECT sku, COALESCE(maneja_lotes, 0)
      INTO v_sku, v_maneja_lotes
      FROM producto
     WHERE id = p_producto_id
     LIMIT 1;

    IF v_sku IS NULL AND NOT EXISTS (SELECT 1 FROM producto WHERE id = p_producto_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El producto especificado no existe en el catálogo';
    END IF;

    SET v_sku = COALESCE(NULLIF(TRIM(v_sku), ''), LEFT(p_producto_id, 8));

    -- `maneja_lotes` define si el lote es obligatorio, pero no debe borrar un
    -- lote explícito. Existen productos históricos con esa bandera desactivada
    -- que sí tienen stock físico lotificado; ignorar el lote impediría venderlos.

    -- Si el producto exige lotes y es una salida, el lote es obligatorio
    IF v_maneja_lotes = 1 AND v_lote_limpio IS NULL AND p_delta < 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El producto requiere obligatoriamente especificar un lote para la salida';
    END IF;

    -- 4. Validar lote si aplica
    IF v_lote_limpio IS NOT NULL THEN
        SELECT codigo_lote, estado
          INTO v_lote_codigo, v_lote_estado
          FROM producto_lote
         WHERE id = v_lote_limpio
           AND producto_id = p_producto_id
         LIMIT 1;

        IF v_lote_estado IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El lote especificado no existe o no corresponde a este producto';
        END IF;

        IF p_delta < 0 AND v_allow_neg = 0 AND v_lote_estado IN ('VENCIDO', 'CUARENTENA', 'AGOTADO') THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No se puede dar salida a existencias de un lote vencido, en cuarentena o agotado';
        END IF;
    END IF;

    -- 5. Búsqueda con bloqueo pesimista (FOR UPDATE)
    IF v_lote_limpio IS NOT NULL THEN
        SELECT id, cantidad_actual, cantidad_reservada
          INTO v_stock_id, v_cantidad_actual, v_cantidad_reservada
          FROM stock_almacen
         WHERE almacen_id = p_almacen_id
           AND producto_id = p_producto_id
           AND lote_id = v_lote_limpio
         LIMIT 1
         FOR UPDATE;
    ELSE
        SELECT id, cantidad_actual, cantidad_reservada
          INTO v_stock_id, v_cantidad_actual, v_cantidad_reservada
          FROM stock_almacen
         WHERE almacen_id = p_almacen_id
           AND producto_id = p_producto_id
           AND lote_id IS NULL
         LIMIT 1
         FOR UPDATE;
    END IF;

    -- 6. Si no existe registro en stock_almacen -> CREAR EXISTENCIA
    IF v_stock_id IS NULL THEN
        IF p_delta < 0 AND v_allow_neg IN (0, 2) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Stock insuficiente en el almacén (no existe existencia física registrada)';
        END IF;

        SET v_new_id = UUID();
        SET v_codigo_existencia = CONCAT(
            UPPER(LEFT(REGEXP_REPLACE(v_sku, '[^A-Za-z0-9]', ''), 16)),
            '-',
            UPPER(LEFT(REGEXP_REPLACE(v_lote_codigo, '[^A-Za-z0-9]', ''), 16)),
            '-',
            UPPER(LEFT(REPLACE(p_almacen_id, '-', ''), 8))
        );

        -- Evitar colisión de clave única (VARCHAR 80)
        IF EXISTS (SELECT 1 FROM stock_almacen WHERE codigo_existencia = v_codigo_existencia) THEN
            SET v_codigo_existencia = CONCAT(
                LEFT(v_codigo_existencia, 72),
                '-',
                UPPER(SUBSTRING(REPLACE(UUID(), '-', ''), 1, 6))
            );
        END IF;

        INSERT INTO stock_almacen (
            id,
            almacen_id,
            producto_id,
            lote_id,
            codigo_existencia,
            cantidad_actual,
            cantidad_reservada,
            updated_at
        ) VALUES (
            v_new_id,
            p_almacen_id,
            p_producto_id,
            v_lote_limpio,
            v_codigo_existencia,
            p_delta,
            0,
            NOW()
        );

        SET p_stock_id = v_new_id;
        SET p_cantidad_final = p_delta;
    ELSE
        -- 7. Si ya existe registro -> VALIDAR DISPONIBLE Y ACTUALIZAR
        SET v_disponible = v_cantidad_actual - v_cantidad_reservada;

        IF p_delta < 0 AND v_allow_neg IN (0, 2) AND (v_disponible + p_delta) < 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Stock disponible insuficiente en el almacén para completar la salida';
        END IF;

        UPDATE stock_almacen
           SET cantidad_actual = cantidad_actual + p_delta,
               updated_at = NOW()
         WHERE id = v_stock_id;

        SET p_stock_id = v_stock_id;
        SET p_cantidad_final = v_cantidad_actual + p_delta;
    END IF;

END$$

DELIMITER ;
