-- ============================================
-- MIGRACION: Compras del personal a precio de compra
-- ============================================
-- Empleados y administradores pueden comprar productos del kiosco a su precio
-- de compra.
-- La compra se registra como una venta mas (ventas_kiosco + pagos_venta_kiosco)
-- con es_personal = true y comprador_id = quien compra, asi la caja y los
-- totales cuentan lo que realmente se cobro.
-- ============================================

-- 1. Precio de compra de cada producto (NULL = no se puede comprar como personal)
ALTER TABLE public.productos_kiosco
  ADD COLUMN IF NOT EXISTS precio_compra DECIMAL(10,2) CHECK (precio_compra IS NULL OR precio_compra >= 0);

-- 2. Marcar las ventas que son compras del personal
ALTER TABLE public.ventas_kiosco ADD COLUMN IF NOT EXISTS es_personal BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE public.ventas_kiosco ADD COLUMN IF NOT EXISTS comprador_id UUID REFERENCES auth.users(id);

CREATE INDEX IF NOT EXISTS idx_ventas_kiosco_comprador
  ON public.ventas_kiosco(comprador_id, created_at)
  WHERE es_personal;

-- 3. editar_producto_kiosco con precio de compra
DROP FUNCTION IF EXISTS editar_producto_kiosco(UUID, TEXT, DECIMAL, INTEGER, TEXT, TEXT, BOOLEAN);

CREATE OR REPLACE FUNCTION editar_producto_kiosco(
  p_id UUID,
  p_nombre TEXT,
  p_precio DECIMAL,
  p_stock INTEGER,
  p_codigo_barras TEXT,
  p_imagen_url TEXT DEFAULT NULL,
  p_activo BOOLEAN DEFAULT true,
  p_precio_compra DECIMAL DEFAULT NULL
) RETURNS void AS $$
BEGIN
  IF NOT public.is_admin(auth.uid()) THEN
    RAISE EXCEPTION 'No tienes permisos';
  END IF;

  UPDATE public.productos_kiosco
  SET nombre = p_nombre,
      precio = p_precio,
      stock = p_stock,
      codigo_barras = p_codigo_barras,
      imagen_url = p_imagen_url,
      activo = p_activo,
      precio_compra = p_precio_compra
  WHERE id = p_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- 4. Registrar una compra del personal
-- p_items: [{"producto_id": "...", "cantidad": 1}]
-- p_pagos: [{"tipo_pago": "efectivo", "monto": 2.50}]; la suma debe ser el total
-- a precio de compra.
CREATE OR REPLACE FUNCTION public.registrar_compra_personal_kiosco(
  p_comprador_id UUID,
  p_items JSONB,
  p_pagos JSONB
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_ticket_id UUID := gen_random_uuid();
  v_item RECORD;
  v_pago RECORD;
  v_producto RECORD;
  v_total NUMERIC(10,2) := 0;
  v_suma_pagos NUMERIC(10,2);
  v_metodos INTEGER;
  v_tipo_venta TEXT;
BEGIN
  IF NOT public.is_admin(v_user_id) THEN
    RETURN json_build_object('success', false, 'error', 'No tienes permisos');
  END IF;

  IF p_comprador_id IS NULL OR NOT public.is_admin(p_comprador_id) THEN
    RETURN json_build_object('success', false, 'error', 'El comprador debe ser empleado o administrador');
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RETURN json_build_object('success', false, 'error', 'El carrito esta vacio');
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_items) e
    WHERE (e->>'cantidad') IS NULL OR (e->>'cantidad')::INTEGER <= 0
  ) THEN
    RETURN json_build_object('success', false, 'error', 'Cantidad invalida');
  END IF;

  -- Validar productos, precio de compra y stock (bloqueo en orden de id)
  FOR v_item IN
    SELECT (e->>'producto_id')::UUID AS producto_id, SUM((e->>'cantidad')::INTEGER) AS cantidad
    FROM jsonb_array_elements(p_items) e
    GROUP BY 1 ORDER BY 1
  LOOP
    SELECT * INTO v_producto
    FROM public.productos_kiosco
    WHERE id = v_item.producto_id
    FOR UPDATE;

    IF NOT FOUND OR NOT v_producto.activo THEN
      RETURN json_build_object('success', false, 'error', 'Producto no encontrado o inactivo');
    END IF;

    IF v_producto.precio_compra IS NULL THEN
      RETURN json_build_object('success', false, 'error', v_producto.nombre || ' no tiene precio de compra');
    END IF;

    IF v_producto.stock < v_item.cantidad THEN
      RETURN json_build_object(
        'success', false,
        'error', 'Stock insuficiente de ' || v_producto.nombre || '. Disponible: ' || v_producto.stock
      );
    END IF;

    v_total := v_total + v_producto.precio_compra * v_item.cantidad;
  END LOOP;

  -- Pagos (si el total es 0 no se registra ningun pago)
  IF v_total > 0 THEN
    IF p_pagos IS NULL OR jsonb_typeof(p_pagos) <> 'array' OR jsonb_array_length(p_pagos) = 0 THEN
      RETURN json_build_object('success', false, 'error', 'Indica como se paga la compra');
    END IF;

    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(p_pagos) e
      WHERE (e->>'tipo_pago') IS NULL
         OR (e->>'tipo_pago') NOT IN ('efectivo', 'plin', 'yape', 'qr')
         OR (e->>'monto') IS NULL
         OR (e->>'monto')::NUMERIC <= 0
    ) THEN
      RETURN json_build_object('success', false, 'error', 'Metodo de pago o monto invalido');
    END IF;

    SELECT COALESCE(SUM((e->>'monto')::NUMERIC), 0) INTO v_suma_pagos
    FROM jsonb_array_elements(p_pagos) e;

    IF ABS(v_suma_pagos - v_total) > 0.01 THEN
      RETURN json_build_object(
        'success', false,
        'error', 'Los montos de pago (S/ ' || v_suma_pagos || ') no suman el total (S/ ' || v_total || ')'
      );
    END IF;

    SELECT COUNT(DISTINCT e->>'tipo_pago') INTO v_metodos FROM jsonb_array_elements(p_pagos) e;
    IF v_metodos = 1 THEN
      SELECT e->>'tipo_pago' INTO v_tipo_venta FROM jsonb_array_elements(p_pagos) e LIMIT 1;
    ELSE
      v_tipo_venta := 'mixto';
    END IF;
  ELSE
    v_tipo_venta := 'efectivo';
  END IF;

  FOR v_item IN
    SELECT (e->>'producto_id')::UUID AS producto_id, SUM((e->>'cantidad')::INTEGER) AS cantidad
    FROM jsonb_array_elements(p_items) e
    GROUP BY 1 ORDER BY 1
  LOOP
    UPDATE public.productos_kiosco
    SET stock = stock - v_item.cantidad
    WHERE id = v_item.producto_id
    RETURNING * INTO v_producto;

    INSERT INTO public.ventas_kiosco (
      producto_id, nombre_producto, precio_venta, cantidad, tipo_pago, vendido_por, ticket_id,
      es_personal, comprador_id
    ) VALUES (
      v_item.producto_id, v_producto.nombre, v_producto.precio_compra, v_item.cantidad, v_tipo_venta, v_user_id, v_ticket_id,
      true, p_comprador_id
    );
  END LOOP;

  IF v_total > 0 THEN
    FOR v_pago IN
      SELECT e->>'tipo_pago' AS tipo_pago, SUM((e->>'monto')::NUMERIC) AS monto
      FROM jsonb_array_elements(p_pagos) e
      GROUP BY 1
    LOOP
      INSERT INTO public.pagos_venta_kiosco (ticket_id, tipo_pago, monto)
      VALUES (v_ticket_id, v_pago.tipo_pago, v_pago.monto);
    END LOOP;
  END IF;

  RETURN json_build_object(
    'success', true,
    'ticket_id', v_ticket_id,
    'total', v_total,
    'tipo_pago', v_tipo_venta
  );
END;
$$;

REVOKE ALL ON FUNCTION public.registrar_compra_personal_kiosco(UUID, JSONB, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.registrar_compra_personal_kiosco(UUID, JSONB, JSONB) TO authenticated;

SELECT 'Migracion compras del personal completada' as estado;
