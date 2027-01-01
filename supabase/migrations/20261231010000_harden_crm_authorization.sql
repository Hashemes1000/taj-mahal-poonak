-- Stop adviser self-promotion and remove anonymous table access.
DROP POLICY IF EXISTS profiles_update_self_or_manager ON public.profiles;
CREATE POLICY profiles_update_manager_only ON public.profiles
FOR UPDATE TO authenticated
USING ((SELECT private.is_manager()))
WITH CHECK ((SELECT private.is_manager()));
REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM anon;

REVOKE EXECUTE ON FUNCTION private.is_manager() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION private.has_client_access(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION private.can_manage_client(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.is_manager() TO authenticated;
GRANT EXECUTE ON FUNCTION private.has_client_access(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_manage_client(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION private.consume_adviser_activation_code(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.consume_adviser_activation_code(text,text) TO service_role;

-- A client owner can edit their own record but only a manager can transfer it.
DROP POLICY IF EXISTS clients_update_owner_or_manager ON public.clients;
CREATE POLICY clients_update_owner_or_manager ON public.clients
FOR UPDATE TO authenticated
USING ((SELECT private.can_manage_client(id)))
WITH CHECK ((SELECT private.is_manager()) OR owner_id = (SELECT auth.uid()));

-- Enforce active status in RLS, not only in the mobile UI. This revokes data
-- access immediately for deactivated accounts even while an old JWT is valid.
CREATE OR REPLACE FUNCTION private.is_active_user()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = (SELECT auth.uid()) AND p.is_active = true
  );
$function$;
REVOKE EXECUTE ON FUNCTION private.is_active_user() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.is_active_user() TO authenticated;

CREATE OR REPLACE FUNCTION private.has_client_access(p_client_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
  SELECT private.is_active_user() AND (
    private.is_manager()
    OR EXISTS (SELECT 1 FROM public.clients c WHERE c.id=p_client_id AND c.owner_id=(SELECT auth.uid()))
    OR EXISTS (SELECT 1 FROM public.client_collaborators cc WHERE cc.client_id=p_client_id AND cc.user_id=(SELECT auth.uid()))
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_manage_client(p_client_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
  SELECT private.is_active_user() AND (
    private.is_manager()
    OR EXISTS (SELECT 1 FROM public.clients c WHERE c.id=p_client_id AND c.owner_id=(SELECT auth.uid()))
  );
$function$;

DROP POLICY IF EXISTS clients_insert_owner ON public.clients;
CREATE POLICY clients_insert_owner ON public.clients FOR INSERT TO authenticated
WITH CHECK (private.is_active_user() AND owner_id=(SELECT auth.uid()));
DROP POLICY IF EXISTS clients_update_owner_or_manager ON public.clients;
CREATE POLICY clients_update_owner_or_manager ON public.clients FOR UPDATE TO authenticated
USING (private.can_manage_client(id))
WITH CHECK (private.is_active_user() AND (private.is_manager() OR owner_id=(SELECT auth.uid())));
DROP POLICY IF EXISTS clients_delete_owner_or_manager ON public.clients;
CREATE POLICY clients_delete_owner_or_manager ON public.clients FOR DELETE TO authenticated
USING (private.can_manage_client(id));

DROP POLICY IF EXISTS activities_insert_actor ON public.activities;
CREATE POLICY activities_insert_actor ON public.activities FOR INSERT TO authenticated
WITH CHECK (private.is_active_user() AND actor_id=(SELECT auth.uid())
  AND (client_id IS NULL OR private.has_client_access(client_id)));
DROP POLICY IF EXISTS activities_read_actor_related_manager ON public.activities;
CREATE POLICY activities_read_actor_related_manager ON public.activities FOR SELECT TO authenticated
USING (private.is_active_user() AND (actor_id=(SELECT auth.uid()) OR private.is_manager()
  OR (client_id IS NOT NULL AND private.has_client_access(client_id))));

DROP POLICY IF EXISTS deal_participants_insert_self_or_manager ON public.deal_participants;
CREATE POLICY deal_participants_insert_self_or_manager ON public.deal_participants FOR INSERT TO authenticated
WITH CHECK (private.is_active_user() AND (user_id=(SELECT auth.uid()) OR private.is_manager())
  AND ((client_id IS NOT NULL AND private.has_client_access(client_id))
    OR (property_file_id IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.property_files pf WHERE pf.id=deal_participants.property_file_id
        AND (pf.owner_id=(SELECT auth.uid()) OR pf.visibility='public' OR private.is_manager())
    ))));
DROP POLICY IF EXISTS deal_participants_read_related ON public.deal_participants;
CREATE POLICY deal_participants_read_related ON public.deal_participants FOR SELECT TO authenticated
USING (private.is_active_user() AND (user_id=(SELECT auth.uid()) OR private.is_manager()
  OR (client_id IS NOT NULL AND private.has_client_access(client_id))
  OR EXISTS (SELECT 1 FROM public.property_files pf WHERE pf.id=deal_participants.property_file_id
    AND (pf.owner_id=(SELECT auth.uid()) OR pf.visibility='public'))));
DROP POLICY IF EXISTS deal_participants_update_manager_only ON public.deal_participants;
CREATE POLICY deal_participants_update_manager_only ON public.deal_participants FOR UPDATE TO authenticated
USING (private.is_manager()) WITH CHECK (private.is_manager());

DROP POLICY IF EXISTS followups_insert_owner ON public.followups;
CREATE POLICY followups_insert_owner ON public.followups FOR INSERT TO authenticated
WITH CHECK (private.is_active_user() AND owner_id=(SELECT auth.uid())
  AND (client_id IS NULL OR private.has_client_access(client_id)));
DROP POLICY IF EXISTS followups_read_owner_manager ON public.followups;
CREATE POLICY followups_read_owner_manager ON public.followups FOR SELECT TO authenticated
USING (private.is_active_user() AND (owner_id=(SELECT auth.uid()) OR private.is_manager()));
DROP POLICY IF EXISTS followups_update_owner_manager ON public.followups;
CREATE POLICY followups_update_owner_manager ON public.followups FOR UPDATE TO authenticated
USING (private.is_active_user() AND (owner_id=(SELECT auth.uid()) OR private.is_manager()))
WITH CHECK (private.is_active_user() AND (owner_id=(SELECT auth.uid()) OR private.is_manager())
  AND (client_id IS NULL OR private.has_client_access(client_id)));
DROP POLICY IF EXISTS followups_delete_owner_manager ON public.followups;
CREATE POLICY followups_delete_owner_manager ON public.followups FOR DELETE TO authenticated
USING (private.is_active_user() AND (owner_id=(SELECT auth.uid()) OR private.is_manager()));

DROP POLICY IF EXISTS property_files_insert_owner ON public.property_files;
CREATE POLICY property_files_insert_owner ON public.property_files FOR INSERT TO authenticated
WITH CHECK (private.is_active_user() AND owner_id=(SELECT auth.uid())
  AND (linked_client_id IS NULL OR private.has_client_access(linked_client_id)));
DROP POLICY IF EXISTS property_files_read_visibility_owner_manager ON public.property_files;
CREATE POLICY property_files_read_visibility_owner_manager ON public.property_files FOR SELECT TO authenticated
USING (private.is_active_user() AND (visibility='public' OR owner_id=(SELECT auth.uid()) OR private.is_manager()));
DROP POLICY IF EXISTS property_files_update_owner_manager ON public.property_files;
CREATE POLICY property_files_update_owner_manager ON public.property_files FOR UPDATE TO authenticated
USING (private.is_active_user() AND (owner_id=(SELECT auth.uid()) OR private.is_manager()))
WITH CHECK (private.is_active_user() AND (owner_id=(SELECT auth.uid()) OR private.is_manager())
  AND (linked_client_id IS NULL OR private.has_client_access(linked_client_id)));
DROP POLICY IF EXISTS property_files_delete_owner_manager ON public.property_files;
CREATE POLICY property_files_delete_owner_manager ON public.property_files FOR DELETE TO authenticated
USING (private.is_active_user() AND (owner_id=(SELECT auth.uid()) OR private.is_manager()));
