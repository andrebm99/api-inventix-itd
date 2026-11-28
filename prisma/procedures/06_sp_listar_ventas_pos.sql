-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_listar_ventas_pos
-- DESCRIPCIÓN: Consulta el listado de comprobantes de venta para la grilla POS:
--   1. Sanitiza parámetros vacíos ('') a NULL con NULLIF(TRIM()).
--   2. Protege los límites de paginación (clamped entre 1 y 500 filas).
--   3. Permite filtrar por fragmento de día / turno horario (fecha_desde / fecha_hasta).
--   4. Permite filtrar por sucursal, almacén, cajero, estado y método de pago.
--   5. Agregación de unidades y medios de pago con FORMAT(monto, 2) y orden cronológico.
--   6. Subconsultas correlacionadas indexadas por venta_id para no materializar
--      históricos masivos en tablas temporales.
--   7. Orden determinista por fecha_venta DESC, id DESC para paginación estable.
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_listar_ventas_pos`;

DELIMITER $$

CREATE PROCEDURE `sp_listar_ventas_pos`(
    IN p_negocio_id CHAR(36),
    IN p_sucursal_id CHAR(36),
    IN p_almacen_id CHAR(36),
    IN p_usuario_id CHAR(36),
    IN p_metodo_pago_id CHAR(36),
    IN p_estado VARCHAR(20),
    IN p_fecha_desde DATETIME,
    IN p_fecha_hasta DATETIME,
    IN p_limite INT,
    IN p_offset INT
)
sp_block: BEGIN
    DECLARE v_negocio_id CHAR(36);
    DECLARE v_sucursal_id CHAR(36);
    DECLARE v_almacen_id CHAR(36);
    DECLARE v_usuario_id CHAR(36);
    DECLARE v_metodo_pago_id CHAR(36);
    DECLARE v_estado VARCHAR(20);
    DECLARE v_limite INT;
    DECLARE v_offset INT;

    SET v_negocio_id = NULLIF(TRIM(p_negocio_id), '');
    SET v_sucursal_id = NULLIF(TRIM(p_sucursal_id), '');
    SET v_almacen_id = NULLIF(TRIM(p_almacen_id), '');
    SET v_usuario_id = NULLIF(TRIM(p_usuario_id), '');
    SET v_metodo_pago_id = NULLIF(TRIM(p_metodo_pago_id), '');
    SET v_estado = UPPER(NULLIF(TRIM(p_estado), ''));

    IF v_negocio_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para consultar ventas';
    END IF;

    -- Protección contra desbordamiento o valores negativos en paginación
    SET v_limite = LEAST(GREATEST(COALESCE(p_limite, 100), 1), 500);
    SET v_offset = GREATEST(COALESCE(p_offset, 0), 0);

    SELECT
        ROW_NUMBER() OVER(ORDER BY v.fecha_venta DESC, v.id DESC) AS fila_nro,
        v.id,
        v.numero_comprobante,
        v.fecha_venta,
        v.estado,
        v.subtotal,
        v.descuento_global,
        v.impuesto,
        v.total,
        v.sucursal_id,
        s.nombre AS sucursal_nombre,
        v.almacen_despacho_id,
        a.nombre AS almacen_nombre,
        v.usuario_id,
        u.nombre AS usuario_nombre,
        u.correo AS usuario_correo,
        v.movimiento_id,
        (SELECT COALESCE(SUM(dv.cantidad), 0)
           FROM detalle_venta dv
          WHERE dv.venta_id = v.id
        ) AS total_unidades,
        (SELECT GROUP_CONCAT(CONCAT(mp.nombre, ' (S/ ', FORMAT(pv.monto, 2), ')') ORDER BY pv.fecha_pago ASC SEPARATOR ', ')
           FROM pago_venta pv
          INNER JOIN metodo_pago mp ON mp.id = pv.metodo_pago_id
          WHERE pv.venta_id = v.id
        ) AS metodos_pago_resumen,
        COUNT(*) OVER() AS total_registros
    FROM venta v
    INNER JOIN sucursal s ON s.id = v.sucursal_id
    INNER JOIN almacen a ON a.id = v.almacen_despacho_id
    INNER JOIN usuario u ON u.id = v.usuario_id
    WHERE v.negocio_id = v_negocio_id
      AND (v_sucursal_id IS NULL OR v.sucursal_id = v_sucursal_id)
      AND (v_almacen_id IS NULL OR v.almacen_despacho_id = v_almacen_id)
      AND (v_usuario_id IS NULL OR v.usuario_id = v_usuario_id)
      AND (v_estado IS NULL OR v.estado = v_estado)
      AND (p_fecha_desde IS NULL OR v.fecha_venta >= p_fecha_desde)
      AND (p_fecha_hasta IS NULL OR v.fecha_venta <= p_fecha_hasta)
      AND (v_metodo_pago_id IS NULL OR EXISTS (
          SELECT 1
            FROM pago_venta pv_f
           WHERE pv_f.venta_id = v.id
             AND pv_f.metodo_pago_id = v_metodo_pago_id
      ))
    ORDER BY v.fecha_venta DESC, v.id DESC
    LIMIT v_limite OFFSET v_offset;

END sp_block$$

DELIMITER ;
