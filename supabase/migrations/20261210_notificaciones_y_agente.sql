-- ==============================================================================
-- MERCADO DE CRISTALES - NOTIFICACIONES AUTOMÁTICAS Y RPCs PARA AGENTE IA
-- Archivo: supabase/migrations/20261210_notificaciones_y_agente.sql
-- ==============================================================================

-- 1. Nuevas columnas en casos para notificaciones al asegurado
ALTER TABLE public.casos
  ADD COLUMN IF NOT EXISTS asegurado_email TEXT,
  ADD COLUMN IF NOT EXISTS acepta_notificaciones BOOLEAN NOT NULL DEFAULT TRUE;

-- 2. Tabla de cola de notificaciones (consumida por n8n cada minuto)
CREATE TABLE IF NOT EXISTS public.notificaciones (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  caso_id UUID NOT NULL REFERENCES public.casos(id) ON DELETE CASCADE,
  estado_anterior TEXT,
  estado_nuevo TEXT NOT NULL,
  payload JSONB NOT NULL,
  whatsapp_estado TEXT NOT NULL DEFAULT 'PENDIENTE' CHECK (whatsapp_estado IN ('PENDIENTE', 'ENVIADO', 'OMITIDO', 'ERROR')),
  whatsapp_error TEXT,
  email_estado TEXT NOT NULL DEFAULT 'PENDIENTE' CHECK (email_estado IN ('PENDIENTE', 'ENVIADO', 'OMITIDO', 'ERROR')),
  email_error TEXT,
  intentos INT NOT NULL DEFAULT 0,
  procesada BOOLEAN NOT NULL DEFAULT FALSE,
  procesada_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_notificaciones_pendientes
  ON public.notificaciones(created_at)
  WHERE procesada = FALSE;

ALTER TABLE public.notificaciones ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Admin y Supervisor leen notificaciones"
  ON public.notificaciones FOR SELECT
  USING (public.current_user_role() IN ('ADMIN', 'SUPERVISOR'));

-- 3. Trigger automático al insertar caso o cambiar estado_operativo
CREATE OR REPLACE FUNCTION public.fn_encolar_notificacion_estado()
RETURNS TRIGGER AS $$
DECLARE
  _prestador_nombre TEXT;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.estado_operativo IS NOT DISTINCT FROM OLD.estado_operativo THEN
    RETURN NEW;
  END IF;

  IF NEW.prestador_id IS NOT NULL THEN
    SELECT nombre INTO _prestador_nombre FROM public.prestadores WHERE id = NEW.prestador_id;
  END IF;

  INSERT INTO public.notificaciones (
    caso_id,
    estado_anterior,
    estado_nuevo,
    payload
  )
  VALUES (
    NEW.id,
    CASE WHEN TG_OP = 'UPDATE' THEN OLD.estado_operativo ELSE NULL END,
    NEW.estado_operativo,
    jsonb_build_object(
      'nro_trabajo', NEW.nro_trabajo,
      'nro_siniestro', NEW.nro_siniestro,
      'nombre', NEW.asegurado_nombre,
      'tel', NEW.asegurado_tel,
      'email', NEW.asegurado_email,
      'acepta_notificaciones', NEW.acepta_notificaciones,
      'fecha_visita', NEW.fecha_visita_coordinada,
      'prestador', _prestador_nombre
    )
  );

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DROP TRIGGER IF EXISTS tr_casos_notificar_estado ON public.casos;
CREATE TRIGGER tr_casos_notificar_estado
  AFTER INSERT OR UPDATE OF estado_operativo ON public.casos
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_encolar_notificacion_estado();

-- 4. RPCs para el Agente IA (acciones operativas con auditoría)

-- 4a. Actualizar datos de contacto del asegurado
CREATE OR REPLACE FUNCTION public.rpc_actualizar_contacto_caso(
  _caso_id UUID,
  _tel TEXT DEFAULT NULL,
  _email TEXT DEFAULT NULL,
  _direccion TEXT DEFAULT NULL,
  _ciudad TEXT DEFAULT NULL
)
RETURNS VOID AS $$
DECLARE
  _user_role TEXT;
  _user_name TEXT;
BEGIN
  _user_role := public.current_user_role();
  IF _user_role NOT IN ('ADMIN', 'SUPERVISOR', 'OPERATOR') THEN
    RAISE EXCEPTION 'Acceso denegado: El rol % no puede editar datos de contacto.', _user_role;
  END IF;

  SELECT nombre INTO _user_name FROM public.profiles WHERE id = auth.uid();

  UPDATE public.casos
  SET
    asegurado_tel = COALESCE(NULLIF(TRIM(_tel), ''), asegurado_tel),
    asegurado_email = COALESCE(NULLIF(TRIM(_email), ''), asegurado_email),
    asegurado_direccion = COALESCE(NULLIF(TRIM(_direccion), ''), asegurado_direccion),
    asegurado_ciudad = COALESCE(NULLIF(TRIM(_ciudad), ''), asegurado_ciudad),
    updated_at = NOW()
  WHERE id = _caso_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Caso no encontrado.';
  END IF;

  INSERT INTO public.eventos (caso_id, usuario, rol, evento, descripcion)
  VALUES (
    _caso_id,
    COALESCE(_user_name, 'Asistente IA'),
    _user_role,
    'ACTUALIZACION_CONTACTO',
    'Datos de contacto del asegurado actualizados.'
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE EXECUTE ON FUNCTION public.rpc_actualizar_contacto_caso FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_actualizar_contacto_caso TO authenticated;

-- 4b. Asignar prestador (vidriero) al caso
CREATE OR REPLACE FUNCTION public.rpc_asignar_prestador(
  _caso_id UUID,
  _prestador_id UUID
)
RETURNS VOID AS $$
DECLARE
  _user_role TEXT;
  _user_name TEXT;
  _prestador_nombre TEXT;
BEGIN
  _user_role := public.current_user_role();
  IF _user_role NOT IN ('ADMIN', 'SUPERVISOR', 'OPERATOR') THEN
    RAISE EXCEPTION 'Acceso denegado: El rol % no puede asignar prestadores.', _user_role;
  END IF;

  SELECT nombre INTO _prestador_nombre FROM public.prestadores WHERE id = _prestador_id AND activo = TRUE;
  IF _prestador_nombre IS NULL THEN
    RAISE EXCEPTION 'Prestador no encontrado o inactivo.';
  END IF;

  SELECT nombre INTO _user_name FROM public.profiles WHERE id = auth.uid();

  UPDATE public.casos
  SET
    prestador_id = _prestador_id,
    fecha_derivacion = COALESCE(fecha_derivacion, NOW()),
    updated_at = NOW()
  WHERE id = _caso_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Caso no encontrado.';
  END IF;

  INSERT INTO public.eventos (caso_id, usuario, rol, evento, descripcion)
  VALUES (
    _caso_id,
    COALESCE(_user_name, 'Asistente IA'),
    _user_role,
    'ASIGNACION_PRESTADOR',
    CONCAT('Prestador asignado: ', _prestador_nombre)
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE EXECUTE ON FUNCTION public.rpc_asignar_prestador FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_asignar_prestador TO authenticated;

-- 4c. Coordinar fecha de visita (pasa automáticamente a VISITA_COORDINADA y dispara aviso)
CREATE OR REPLACE FUNCTION public.rpc_coordinar_visita(
  _caso_id UUID,
  _fecha TIMESTAMPTZ
)
RETURNS VOID AS $$
DECLARE
  _user_role TEXT;
  _user_name TEXT;
BEGIN
  _user_role := public.current_user_role();
  IF _user_role NOT IN ('ADMIN', 'SUPERVISOR', 'OPERATOR') THEN
    RAISE EXCEPTION 'Acceso denegado: El rol % no puede coordinar visitas.', _user_role;
  END IF;

  SELECT nombre INTO _user_name FROM public.profiles WHERE id = auth.uid();

  UPDATE public.casos
  SET
    fecha_visita_coordinada = _fecha,
    estado_operativo = 'VISITA_COORDINADA',
    updated_at = NOW()
  WHERE id = _caso_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Caso no encontrado.';
  END IF;

  INSERT INTO public.eventos (caso_id, usuario, rol, evento, descripcion)
  VALUES (
    _caso_id,
    COALESCE(_user_name, 'Asistente IA'),
    _user_role,
    'VISITA_COORDINADA',
    CONCAT('Visita coordinada para ', to_char(_fecha AT TIME ZONE 'America/Argentina/Buenos_Aires', 'DD/MM/YYYY HH24:MI'))
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE EXECUTE ON FUNCTION public.rpc_coordinar_visita FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_coordinar_visita TO authenticated;
