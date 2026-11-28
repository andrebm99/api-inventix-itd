-- ====================================================================
-- PROCEDIMIENTO ALMACENADO: sp_metricas_caja_ventas
-- DESCRIPCIÓN: Calcula las métricas contables y el arqueo de caja de ventas:
--   1. Optimizado con CTE (Common Table Expressions) en un solo escaneo.
--   2. Permite filtrar por fragmento de día / turno horario (fecha_desde / fecha_hasta).
--   3. Permite filtrar por sucursal, almacén, cajero y método de pago.
--   4. Separa estrictamente comprobantes EMITIDOS de comprobantes ANULADOS.
--   5. Discrimina con exactitud el Efectivo Físico (arqueo de gaveta) de pagos
--      digitales (Tarjetas POS, Yape, Plin, Transferencias).
--   Retorna:
--     - Resultset 1: Totales consolidados de caja y comprobantes.
--     - Resultset 2: Desglose detallado por método de pago.
-- ====================================================================

USE `inventixs`;

DROP PROCEDURE IF EXISTS `sp_metricas_caja_ventas`;

DELIMITER $$

CREATE PROCEDURE `sp_metricas_caja_ventas`(
    IN p_negocio_id CHAR(36),
    IN p_sucursal_id CHAR(36),
    IN p_almacen_id CHAR(36),
    IN p_usuario_id CHAR(36),
    IN p_metodo_pago_id CHAR(36),
    IN p_fecha_desde DATETIME,
    IN p_fecha_hasta DATETIME
)
sp_block: BEGIN
    DECLARE v_desde DATETIME;
    DECLARE v_hasta DATETIME;

    IF p_negocio_id IS NULL OR TRIM(p_negocio_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El ID del negocio es requerido para calcular métricas de caja';
    END IF;

    SET v_desde = COALESCE(p_fecha_desde, TIMESTAMP(CURDATE(), '00:00:00'));
    SET v_hasta = COALESCE(p_fecha_hasta, TIMESTAMP(CURDATE(), '23:59:59'));

    -- RESULTSET 1: Resumen Consolidado de Caja (1 pasada ventas + 1 pasada pagos)
    WITH ventas_filtradas AS (
        SELECT
            v.id,
            v.estado,
            v.subtotal,
            v.impuesto,
            v.total
        FROM venta v
        WHERE v.negocio_id = p_negocio_id
          AND v.fecha_venta BETWEEN v_desde AND v_hasta
          AND (p_sucursal_id IS NULL OR v.sucursal_id = p_sucursal_id)
          AND (p_almacen_id IS NULL OR v.almacen_despacho_id = p_almacen_id)
          AND (p_usuario_id IS NULL OR v.usuario_id = p_usuario_id)
          AND (
              p_metodo_pago_id IS NULL
              OR EXISTS (
                  SELECT 1
                    FROM pago_venta pv
                   WHERE pv.venta_id = v.id
                     AND pv.metodo_pago_id = p_metodo_pago_id
              )
          )
    ),
    resumen_ventas AS (
        SELECT
            COUNT(CASE WHEN estado = 'EMITIDA' THEN 1 END) AS total_ventas_emitidas,
            COALESCE(SUM(CASE WHEN estado = 'EMITIDA' THEN subtotal ELSE 0.00 END), 0.00) AS subtotal_neto,
            COALESCE(SUM(CASE WHEN estado = 'EMITIDA' THEN impuesto ELSE 0.00 END), 0.00) AS impuesto_total,
            COALESCE(SUM(CASE WHEN estado = 'EMITIDA' THEN total ELSE 0.00 END), 0.00) AS monto_total_facturado,
            COUNT(CASE WHEN estado = 'ANULADA' THEN 1 END) AS total_ventas_anuladas,
            COALESCE(SUM(CASE WHEN estado = 'ANULADA' THEN total ELSE 0.00 END), 0.00) AS monto_total_anulado
        FROM ventas_filtradas
    ),
    resumen_pagos AS (
        SELECT
            COALESCE(SUM(CASE WHEN UPPER(mp.nombre) LIKE '%EFECTIVO%' THEN pv.monto ELSE 0.00 END), 0.00) AS monto_efectivo_caja,
            COALESCE(SUM(CASE WHEN UPPER(mp.nombre) LIKE '%TARJETA%' OR UPPER(mp.nombre) LIKE '%POS%' THEN pv.monto ELSE 0.00 END), 0.00) AS monto_tarjetas_pos,
            COALESCE(SUM(CASE WHEN UPPER(mp.nombre) LIKE '%YAPE%' OR UPPER(mp.nombre) LIKE '%PLIN%' OR UPPER(mp.nombre) LIKE '%TRANSFERENCIA%' THEN pv.monto ELSE 0.00 END), 0.00) AS monto_billeteras_digitales,
            COALESCE(SUM(CASE WHEN UPPER(mp.nombre) NOT LIKE '%EFECTIVO%' THEN pv.monto ELSE 0.00 END), 0.00) AS monto_total_digital
        FROM ventas_filtradas vf
        INNER JOIN pago_venta pv ON pv.venta_id = vf.id
        INNER JOIN metodo_pago mp ON mp.id = pv.metodo_pago_id
        WHERE vf.estado = 'EMITIDA'
          AND (p_metodo_pago_id IS NULL OR pv.metodo_pago_id = p_metodo_pago_id)
    )
    SELECT
        rv.total_ventas_emitidas,
        rv.subtotal_neto,
        rv.impuesto_total,
        rv.monto_total_facturado,
        rp.monto_efectivo_caja,
        rp.monto_tarjetas_pos,
        rp.monto_billeteras_digitales,
        rp.monto_total_digital,
        rv.total_ventas_anuladas,
        rv.monto_total_anulado,
        v_desde AS periodo_desde,
        v_hasta AS periodo_hasta
    FROM resumen_ventas rv
    CROSS JOIN resumen_pagos rp;

    -- RESULTSET 2: Desglose por Método de Pago
    SELECT
        mp.id AS metodo_pago_id,
        mp.nombre AS metodo_nombre,
        COUNT(pv.id) AS cantidad_operaciones,
        COALESCE(SUM(pv.monto), 0.00) AS monto_recaudado
    FROM pago_venta pv
    INNER JOIN venta v ON v.id = pv.venta_id
    INNER JOIN metodo_pago mp ON mp.id = pv.metodo_pago_id
    WHERE v.negocio_id = p_negocio_id
      AND v.estado = 'EMITIDA'
      AND v.fecha_venta BETWEEN v_desde AND v_hasta
      AND (p_sucursal_id IS NULL OR v.sucursal_id = p_sucursal_id)
      AND (p_almacen_id IS NULL OR v.almacen_despacho_id = p_almacen_id)
      AND (p_usuario_id IS NULL OR v.usuario_id = p_usuario_id)
      AND (p_metodo_pago_id IS NULL OR pv.metodo_pago_id = p_metodo_pago_id)
    GROUP BY mp.id, mp.nombre
    ORDER BY monto_recaudado DESC;

END sp_block$$

DELIMITER ;
