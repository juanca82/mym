/*
  # Endurecimiento de seguridad (diciembre 2026)

  Corrige los errores y avisos del Security/Performance Advisor de Supabase:
    - ERROR rls_disabled_in_public / policy_exists_rls_disabled (user_profiles, user_time_reports)
    - Políticas que dejaban leer/escribir sin iniciar sesión (anon / "Public read access")
    - Escalada de privilegios: cualquier usuario podía ponerse role = 'admin'
    - "Admin full access" comprobaba el rol de la FILA, no el de quien hace la consulta
    - rls_policy_always_true en incidents (INSERT con WITH CHECK (true))
    - multiple_permissive_policies / auth_rls_initplan (rendimiento)
    - function_search_path_mutable
    - public_bucket_allows_listing (buckets avatars e incidents)
    - pg_graphql_*_table_exposed (la app no usa GraphQL)

  Roles:  admin, manager, supervisor  = "staff"   |   worker = trabajador
  Es idempotente: se puede ejecutar más de una vez.
*/

BEGIN;

-------------------------------------------------------------------------------
-- 0. Funciones auxiliares en un esquema NO expuesto por la API
-------------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon;
GRANT USAGE ON SCHEMA private TO authenticated;

-- Rol del usuario que hace la consulta (NULL si no tiene perfil).
-- SECURITY DEFINER para poder leer user_profiles sin recursión de RLS.
CREATE OR REPLACE FUNCTION private.get_my_role()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT role::text FROM public.user_profiles WHERE id = (SELECT auth.uid());
$$;

CREATE OR REPLACE FUNCTION private.is_staff()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(private.get_my_role() IN ('admin', 'manager', 'supervisor'), false);
$$;

REVOKE ALL ON FUNCTION private.get_my_role() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.is_staff()   FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.get_my_role() TO authenticated;
GRANT EXECUTE ON FUNCTION private.is_staff()   TO authenticated;

-------------------------------------------------------------------------------
-- 1. Borrar TODAS las políticas actuales de las tablas de la app
--    (en la base real hay ~30 duplicadas, varias abiertas a anon)
-------------------------------------------------------------------------------
DO $$
DECLARE pol record;
BEGIN
  FOR pol IN
    SELECT policyname, tablename FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('user_profiles', 'projects', 'tasks', 'time_entries',
                        'incidents', 'user_time_reports')
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', pol.policyname, pol.tablename);
  END LOOP;
END $$;

-------------------------------------------------------------------------------
-- 2. Activar RLS en todas las tablas y quitar todo acceso anónimo
-------------------------------------------------------------------------------
ALTER TABLE public.user_profiles     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.projects          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tasks             ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.time_entries      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.incidents         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_time_reports ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon;

-------------------------------------------------------------------------------
-- 3. user_profiles
-------------------------------------------------------------------------------
CREATE POLICY "profiles_select" ON public.user_profiles
  FOR SELECT TO authenticated
  USING (id = (SELECT auth.uid()) OR (SELECT private.is_staff()));

-- Solo admin crea perfiles desde el cliente (la Edge Function create-user usa service_role)
CREATE POLICY "profiles_insert_admin" ON public.user_profiles
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.get_my_role()) = 'admin');

CREATE POLICY "profiles_update" ON public.user_profiles
  FOR UPDATE TO authenticated
  USING      (id = (SELECT auth.uid()) OR (SELECT private.get_my_role()) = 'admin')
  WITH CHECK (id = (SELECT auth.uid()) OR (SELECT private.get_my_role()) = 'admin');

CREATE POLICY "profiles_delete_admin" ON public.user_profiles
  FOR DELETE TO authenticated
  USING ((SELECT private.get_my_role()) = 'admin');

-- Nadie salvo un admin (o el servidor) puede cambiar un rol: bloquea la escalada a admin
CREATE OR REPLACE FUNCTION private.protect_profile_role()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RETURN NEW;  -- service_role / SQL editor
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'No se puede cambiar el id de un perfil';
  END IF;
  IF NEW.role IS DISTINCT FROM OLD.role AND private.get_my_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Solo un administrador puede cambiar roles';
  END IF;
  IF NEW.id = (SELECT auth.uid()) AND NEW.role IS DISTINCT FROM OLD.role THEN
    RAISE EXCEPTION 'Un administrador no puede cambiar su propio rol';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS protect_profile_role ON public.user_profiles;
CREATE TRIGGER protect_profile_role
  BEFORE UPDATE ON public.user_profiles
  FOR EACH ROW EXECUTE FUNCTION private.protect_profile_role();

-------------------------------------------------------------------------------
-- 4. projects: todos los usuarios con perfil leen; staff gestiona
-------------------------------------------------------------------------------
CREATE POLICY "projects_select" ON public.projects
  FOR SELECT TO authenticated
  USING ((SELECT private.get_my_role()) IS NOT NULL);

CREATE POLICY "projects_insert_staff" ON public.projects
  FOR INSERT TO authenticated WITH CHECK ((SELECT private.is_staff()));

CREATE POLICY "projects_update_staff" ON public.projects
  FOR UPDATE TO authenticated
  USING ((SELECT private.is_staff())) WITH CHECK ((SELECT private.is_staff()));

CREATE POLICY "projects_delete_staff" ON public.projects
  FOR DELETE TO authenticated USING ((SELECT private.is_staff()));

-------------------------------------------------------------------------------
-- 5. tasks: el trabajador ve y cambia el ESTADO de sus tareas; staff gestiona
-------------------------------------------------------------------------------
CREATE POLICY "tasks_select" ON public.tasks
  FOR SELECT TO authenticated
  USING (assigned_to = (SELECT auth.uid()) OR (SELECT private.is_staff()));

CREATE POLICY "tasks_insert_staff" ON public.tasks
  FOR INSERT TO authenticated WITH CHECK ((SELECT private.is_staff()));

CREATE POLICY "tasks_update" ON public.tasks
  FOR UPDATE TO authenticated
  USING      (assigned_to = (SELECT auth.uid()) OR (SELECT private.is_staff()))
  WITH CHECK (assigned_to = (SELECT auth.uid()) OR (SELECT private.is_staff()));

CREATE POLICY "tasks_delete_staff" ON public.tasks
  FOR DELETE TO authenticated USING ((SELECT private.is_staff()));

-- Un trabajador solo puede modificar el campo status (no título, proyecto ni asignación)
CREATE OR REPLACE FUNCTION private.limit_worker_task_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE new_status public.tasks.status%TYPE;
BEGIN
  IF (SELECT auth.uid()) IS NULL OR private.is_staff() THEN
    RETURN NEW;
  END IF;
  new_status := NEW.status;
  NEW := OLD;
  NEW.status := new_status;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS a_limit_worker_task_update ON public.tasks;
CREATE TRIGGER a_limit_worker_task_update
  BEFORE UPDATE ON public.tasks
  FOR EACH ROW EXECUTE FUNCTION private.limit_worker_task_update();

-------------------------------------------------------------------------------
-- 6. time_entries (registro de jornada)
--    - cada uno ficha lo suyo y solo puede tocar su jornada ABIERTA
--    - staff ve todo; solo admin corrige/borra
--    - la hora la pone el servidor (no se puede fichar con hora falsa)
-------------------------------------------------------------------------------
CREATE POLICY "time_entries_select" ON public.time_entries
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()) OR (SELECT private.is_staff()));

CREATE POLICY "time_entries_insert_own" ON public.time_entries
  FOR INSERT TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()));

CREATE POLICY "time_entries_update" ON public.time_entries
  FOR UPDATE TO authenticated
  USING (
    (user_id = (SELECT auth.uid()) AND check_out IS NULL)
    OR (SELECT private.get_my_role()) = 'admin'
  )
  WITH CHECK (
    user_id = (SELECT auth.uid()) OR (SELECT private.get_my_role()) = 'admin'
  );

CREATE POLICY "time_entries_delete_admin" ON public.time_entries
  FOR DELETE TO authenticated
  USING ((SELECT private.get_my_role()) = 'admin');

CREATE OR REPLACE FUNCTION private.enforce_server_time()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF (SELECT auth.uid()) IS NULL OR private.get_my_role() = 'admin' THEN
    RETURN NEW;  -- el admin puede corregir fichajes
  END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.check_in := now();
  ELSE
    NEW.user_id  := OLD.user_id;
    NEW.check_in := OLD.check_in;
    IF NEW.break_start IS DISTINCT FROM OLD.break_start THEN
      NEW.break_start := CASE WHEN OLD.break_start IS NULL THEN now() ELSE OLD.break_start END;
    END IF;
    IF NEW.check_out IS DISTINCT FROM OLD.check_out THEN
      NEW.check_out := CASE WHEN OLD.check_out IS NULL THEN now() ELSE OLD.check_out END;
    END IF;
    -- Mismo cálculo que la app (horas enteras), pero con horas del servidor
    IF NEW.check_out IS NOT NULL THEN
      NEW.total_hours := floor(extract(epoch FROM (NEW.check_out - NEW.check_in)) / 3600);
    ELSE
      NEW.total_hours := OLD.total_hours;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS a_enforce_server_time ON public.time_entries;
CREATE TRIGGER a_enforce_server_time
  BEFORE INSERT OR UPDATE ON public.time_entries
  FOR EACH ROW EXECUTE FUNCTION private.enforce_server_time();

-------------------------------------------------------------------------------
-- 7. incidents: cada uno reporta a su nombre y ve las suyas; staff gestiona
-------------------------------------------------------------------------------
CREATE POLICY "incidents_select" ON public.incidents
  FOR SELECT TO authenticated
  USING (reported_by = (SELECT auth.uid()) OR (SELECT private.is_staff()));

CREATE POLICY "incidents_insert_own" ON public.incidents
  FOR INSERT TO authenticated
  WITH CHECK (
    reported_by = (SELECT auth.uid())
    AND (SELECT private.get_my_role()) IS NOT NULL
  );

CREATE POLICY "incidents_update_staff" ON public.incidents
  FOR UPDATE TO authenticated
  USING ((SELECT private.is_staff())) WITH CHECK ((SELECT private.is_staff()));

CREATE POLICY "incidents_delete_staff" ON public.incidents
  FOR DELETE TO authenticated USING ((SELECT private.is_staff()));

-------------------------------------------------------------------------------
-- 8. user_time_reports: solo lectura (la rellena un trigger)
-------------------------------------------------------------------------------
CREATE POLICY "time_reports_select" ON public.user_time_reports
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()) OR (SELECT private.is_staff()));

-------------------------------------------------------------------------------
-- 9. Funciones existentes: search_path fijo (function_search_path_mutable).
--    update_user_time_reports escribe en user_time_reports, que ahora tiene RLS:
--    se ejecuta como su dueño para que fichar siga funcionando.
-------------------------------------------------------------------------------
DO $$
DECLARE fn record;
BEGIN
  FOR fn IN
    SELECT p.oid::regprocedure AS sig, p.proname
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN ('update_total_hours', 'update_updated_at_column', 'update_user_time_reports')
  LOOP
    EXECUTE format('ALTER FUNCTION %s SET search_path = public, pg_temp', fn.sig);
    IF fn.proname = 'update_user_time_reports' THEN
      EXECUTE format('ALTER FUNCTION %s SECURITY DEFINER', fn.sig);
      EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', fn.sig);
    END IF;
  END LOOP;
END $$;

-------------------------------------------------------------------------------
-- 10. Storage: sin listado público; cada usuario solo sube/toca SUS archivos.
--     Los buckets siguen siendo públicos, así que las URLs públicas funcionan.
--     Rutas usadas por la app:
--       avatars   -> avatars/<uid>.jpg
--       incidents -> incidents/<uid>_<timestamp>.<ext>
-------------------------------------------------------------------------------
DO $$
DECLARE pol record;
BEGIN
  FOR pol IN
    SELECT policyname FROM pg_policies
    WHERE schemaname = 'storage' AND tablename = 'objects'
      AND (
        policyname = 'Allow public read access'
        OR COALESCE(qual, '') || COALESCE(with_check, '') ~ '(avatars|incidents)'
      )
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON storage.objects', pol.policyname);
  END LOOP;
END $$;

-- avatars (upsert necesita SELECT + INSERT + UPDATE sobre el propio archivo)
CREATE POLICY "avatars_select_own" ON storage.objects
  FOR SELECT TO authenticated
  USING (bucket_id = 'avatars'
         AND starts_with(storage.filename(name), (SELECT auth.uid())::text || '.'));

CREATE POLICY "avatars_insert_own" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'avatars'
              AND starts_with(storage.filename(name), (SELECT auth.uid())::text || '.'));

CREATE POLICY "avatars_update_own" ON storage.objects
  FOR UPDATE TO authenticated
  USING      (bucket_id = 'avatars'
              AND starts_with(storage.filename(name), (SELECT auth.uid())::text || '.'))
  WITH CHECK (bucket_id = 'avatars'
              AND starts_with(storage.filename(name), (SELECT auth.uid())::text || '.'));

CREATE POLICY "avatars_delete_own" ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'avatars'
         AND starts_with(storage.filename(name), (SELECT auth.uid())::text || '.'));

-- incidents: subir fotos propias; staff puede borrarlas
CREATE POLICY "incident_images_insert_own" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'incidents'
              AND starts_with(storage.filename(name), (SELECT auth.uid())::text || '_'));

CREATE POLICY "incident_images_delete_staff" ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'incidents' AND (SELECT private.is_staff()));

-------------------------------------------------------------------------------
-- 11. GraphQL: la app usa solo la API REST; quitarlo elimina los avisos
--     pg_graphql_*_table_exposed. (Se puede reactivar en Database > Extensions.)
-------------------------------------------------------------------------------
DROP EXTENSION IF EXISTS pg_graphql;

COMMIT;
