-- Supabase CRM schema snapshot (generated from the live project on 2026-12-31).
-- Restore/reference only: this is NOT an incremental migration and must not be
-- run against an already-provisioned project. Apply to a fresh Supabase project
-- with the standard auth schema present, then deploy the Edge Functions separately.

create schema if not exists private;
grant usage on schema public to anon, authenticated, service_role;
grant usage on schema private to authenticated, service_role;

-- 1. Tables
create table if not exists private.adviser_activation_codes (
  id uuid not null default gen_random_uuid(),
  code_hash text not null,
  phone text not null,
  full_name text not null,
  created_by uuid not null,
  created_at timestamp with time zone not null default now(),
  expires_at timestamp with time zone not null,
  used_at timestamp with time zone,
  revoked_at timestamp with time zone
);

create table if not exists public.activities (
  id uuid not null default gen_random_uuid(),
  actor_id uuid not null,
  client_id uuid,
  property_file_id uuid,
  followup_id uuid,
  activity_type text not null,
  description text,
  metadata jsonb not null default '{}'::jsonb,
  occurred_at timestamp with time zone not null default now(),
  created_at timestamp with time zone not null default now(),
  local_record_id text,
  legacy_data jsonb not null default '{}'::jsonb
);

create table if not exists public.client_collaborators (
  id uuid not null default gen_random_uuid(),
  client_id uuid not null,
  user_id uuid not null,
  granted_by uuid not null,
  collaboration_role text not null default 'collaborator'::text,
  created_at timestamp with time zone not null default now()
);

create table if not exists public.client_owner_history (
  id uuid not null default gen_random_uuid(),
  client_id uuid not null,
  previous_owner_id uuid not null,
  new_owner_id uuid not null,
  changed_by uuid,
  changed_at timestamp with time zone not null default now()
);

create table if not exists public.clients (
  id uuid not null default gen_random_uuid(),
  owner_id uuid not null,
  full_name text not null,
  phone text,
  phone_normalized text,
  client_type text not null default 'buyer'::text,
  budget_min numeric,
  budget_max numeric,
  target_areas text[] not null default '{}'::text[],
  requirements text,
  notes text,
  source text,
  status text not null default 'active'::text,
  created_at timestamp with time zone not null default now(),
  updated_at timestamp with time zone not null default now(),
  local_record_id text,
  legacy_data jsonb not null default '{}'::jsonb
);

create table if not exists public.deal_participants (
  id uuid not null default gen_random_uuid(),
  client_id uuid,
  property_file_id uuid,
  user_id uuid not null,
  participant_role text not null,
  status text not null default 'pending'::text,
  confirmed_by uuid,
  created_at timestamp with time zone not null default now(),
  updated_at timestamp with time zone not null default now()
);

create table if not exists public.followups (
  id uuid not null default gen_random_uuid(),
  owner_id uuid not null,
  client_id uuid,
  title text not null,
  description text,
  due_at timestamp with time zone not null,
  priority text not null default 'normal'::text,
  status text not null default 'pending'::text,
  result text,
  completed_at timestamp with time zone,
  created_at timestamp with time zone not null default now(),
  updated_at timestamp with time zone not null default now(),
  local_record_id text,
  legacy_data jsonb not null default '{}'::jsonb
);

create table if not exists public.profiles (
  id uuid not null,
  full_name text not null default ''::text,
  phone text,
  role text not null default 'adviser'::text,
  is_active boolean not null default true,
  created_at timestamp with time zone not null default now(),
  updated_at timestamp with time zone not null default now()
);

create table if not exists public.property_files (
  id uuid not null default gen_random_uuid(),
  owner_id uuid not null,
  visibility text not null default 'private'::text,
  property_type text,
  area_name text,
  address_text text,
  area_m2 numeric,
  bedrooms integer,
  floor integer,
  floors_total integer,
  building_age integer,
  total_price numeric,
  price_per_meter numeric,
  features text[] not null default '{}'::text[],
  description text,
  linked_client_id uuid,
  status text not null default 'active'::text,
  created_at timestamp with time zone not null default now(),
  updated_at timestamp with time zone not null default now(),
  local_record_id text,
  legacy_data jsonb not null default '{}'::jsonb
);

-- 2. Constraints
alter table private.adviser_activation_codes add constraint adviser_activation_codes_code_hash_key UNIQUE (code_hash);
alter table private.adviser_activation_codes add constraint adviser_activation_codes_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id);
alter table private.adviser_activation_codes add constraint adviser_activation_codes_pkey PRIMARY KEY (id);
alter table private.adviser_activation_codes add constraint adviser_activation_expiry_check CHECK ((expires_at > created_at));
alter table public.activities add constraint activities_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES auth.users(id);
alter table public.activities add constraint activities_client_id_fkey FOREIGN KEY (client_id) REFERENCES clients(id) ON DELETE SET NULL;
alter table public.activities add constraint activities_followup_id_fkey FOREIGN KEY (followup_id) REFERENCES followups(id) ON DELETE SET NULL;
alter table public.activities add constraint activities_pkey PRIMARY KEY (id);
alter table public.activities add constraint activities_property_file_id_fkey FOREIGN KEY (property_file_id) REFERENCES property_files(id) ON DELETE SET NULL;
alter table public.client_collaborators add constraint client_collaborators_client_id_fkey FOREIGN KEY (client_id) REFERENCES clients(id) ON DELETE CASCADE;
alter table public.client_collaborators add constraint client_collaborators_client_id_user_id_key UNIQUE (client_id, user_id);
alter table public.client_collaborators add constraint client_collaborators_granted_by_fkey FOREIGN KEY (granted_by) REFERENCES auth.users(id);
alter table public.client_collaborators add constraint client_collaborators_pkey PRIMARY KEY (id);
alter table public.client_collaborators add constraint client_collaborators_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);
alter table public.client_owner_history add constraint client_owner_history_changed_by_fkey FOREIGN KEY (changed_by) REFERENCES auth.users(id);
alter table public.client_owner_history add constraint client_owner_history_client_id_fkey FOREIGN KEY (client_id) REFERENCES clients(id) ON DELETE RESTRICT;
alter table public.client_owner_history add constraint client_owner_history_new_owner_id_fkey FOREIGN KEY (new_owner_id) REFERENCES auth.users(id);
alter table public.client_owner_history add constraint client_owner_history_pkey PRIMARY KEY (id);
alter table public.client_owner_history add constraint client_owner_history_previous_owner_id_fkey FOREIGN KEY (previous_owner_id) REFERENCES auth.users(id);
alter table public.clients add constraint clients_client_type_check CHECK ((client_type = ANY (ARRAY['buyer'::text, 'owner'::text, 'both'::text])));
alter table public.clients add constraint clients_owner_id_fkey FOREIGN KEY (owner_id) REFERENCES auth.users(id);
alter table public.clients add constraint clients_pkey PRIMARY KEY (id);
alter table public.deal_participants add constraint deal_participants_check CHECK (((client_id IS NOT NULL) OR (property_file_id IS NOT NULL)));
alter table public.deal_participants add constraint deal_participants_client_id_fkey FOREIGN KEY (client_id) REFERENCES clients(id) ON DELETE SET NULL;
alter table public.deal_participants add constraint deal_participants_confirmed_by_fkey FOREIGN KEY (confirmed_by) REFERENCES auth.users(id);
alter table public.deal_participants add constraint deal_participants_pkey PRIMARY KEY (id);
alter table public.deal_participants add constraint deal_participants_property_file_id_fkey FOREIGN KEY (property_file_id) REFERENCES property_files(id) ON DELETE SET NULL;
alter table public.deal_participants add constraint deal_participants_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'confirmed'::text, 'rejected'::text])));
alter table public.deal_participants add constraint deal_participants_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);
alter table public.followups add constraint followups_client_id_fkey FOREIGN KEY (client_id) REFERENCES clients(id) ON DELETE SET NULL;
alter table public.followups add constraint followups_owner_id_fkey FOREIGN KEY (owner_id) REFERENCES auth.users(id);
alter table public.followups add constraint followups_pkey PRIMARY KEY (id);
alter table public.followups add constraint followups_priority_check CHECK ((priority = ANY (ARRAY['low'::text, 'normal'::text, 'high'::text, 'urgent'::text])));
alter table public.followups add constraint followups_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'completed'::text, 'cancelled'::text])));
alter table public.profiles add constraint profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;
alter table public.profiles add constraint profiles_pkey PRIMARY KEY (id);
alter table public.profiles add constraint profiles_role_check CHECK ((role = ANY (ARRAY['adviser'::text, 'manager'::text])));
alter table public.property_files add constraint property_files_linked_client_id_fkey FOREIGN KEY (linked_client_id) REFERENCES clients(id) ON DELETE SET NULL;
alter table public.property_files add constraint property_files_owner_id_fkey FOREIGN KEY (owner_id) REFERENCES auth.users(id);
alter table public.property_files add constraint property_files_pkey PRIMARY KEY (id);
alter table public.property_files add constraint property_files_visibility_check CHECK ((visibility = ANY (ARRAY['private'::text, 'public'::text])));

-- 3. Performance indexes
CREATE INDEX adviser_activation_codes_created_by_idx ON private.adviser_activation_codes USING btree (created_by);
CREATE INDEX adviser_activation_codes_pending_idx ON private.adviser_activation_codes USING btree (expires_at) WHERE ((used_at IS NULL) AND (revoked_at IS NULL));
CREATE UNIQUE INDEX activities_actor_local_record_uidx ON public.activities USING btree (actor_id, local_record_id) WHERE (local_record_id IS NOT NULL);
CREATE INDEX activities_actor_time_idx ON public.activities USING btree (actor_id, occurred_at DESC);
CREATE INDEX activities_client_time_idx ON public.activities USING btree (client_id, occurred_at DESC);
CREATE INDEX activities_followup_id_idx ON public.activities USING btree (followup_id) WHERE (followup_id IS NOT NULL);
CREATE INDEX activities_property_file_id_idx ON public.activities USING btree (property_file_id) WHERE (property_file_id IS NOT NULL);
CREATE INDEX client_collaborators_granted_by_idx ON public.client_collaborators USING btree (granted_by);
CREATE INDEX client_collaborators_user_idx ON public.client_collaborators USING btree (user_id);
CREATE INDEX client_owner_history_changed_by_idx ON public.client_owner_history USING btree (changed_by) WHERE (changed_by IS NOT NULL);
CREATE INDEX client_owner_history_client_time_idx ON public.client_owner_history USING btree (client_id, changed_at DESC);
CREATE INDEX client_owner_history_new_owner_idx ON public.client_owner_history USING btree (new_owner_id);
CREATE INDEX client_owner_history_previous_owner_idx ON public.client_owner_history USING btree (previous_owner_id);
CREATE INDEX clients_owner_created_idx ON public.clients USING btree (owner_id, created_at DESC);
CREATE UNIQUE INDEX clients_owner_local_record_uidx ON public.clients USING btree (owner_id, local_record_id) WHERE (local_record_id IS NOT NULL);
CREATE INDEX clients_phone_normalized_idx ON public.clients USING btree (phone_normalized);
CREATE INDEX deal_participants_client_id_idx ON public.deal_participants USING btree (client_id) WHERE (client_id IS NOT NULL);
CREATE INDEX deal_participants_confirmed_by_idx ON public.deal_participants USING btree (confirmed_by) WHERE (confirmed_by IS NOT NULL);
CREATE INDEX deal_participants_property_file_id_idx ON public.deal_participants USING btree (property_file_id) WHERE (property_file_id IS NOT NULL);
CREATE INDEX deal_participants_user_idx ON public.deal_participants USING btree (user_id);
CREATE INDEX followups_client_id_idx ON public.followups USING btree (client_id) WHERE (client_id IS NOT NULL);
CREATE INDEX followups_owner_due_idx ON public.followups USING btree (owner_id, due_at);
CREATE UNIQUE INDEX followups_owner_local_record_uidx ON public.followups USING btree (owner_id, local_record_id) WHERE (local_record_id IS NOT NULL);
CREATE INDEX followups_status_due_idx ON public.followups USING btree (status, due_at);
CREATE INDEX property_files_linked_client_id_idx ON public.property_files USING btree (linked_client_id) WHERE (linked_client_id IS NOT NULL);
CREATE INDEX property_files_owner_created_idx ON public.property_files USING btree (owner_id, created_at DESC);
CREATE UNIQUE INDEX property_files_owner_local_record_uidx ON public.property_files USING btree (owner_id, local_record_id) WHERE (local_record_id IS NOT NULL);
CREATE INDEX property_files_visibility_idx ON public.property_files USING btree (visibility, created_at DESC);

-- 4. RLS helper and trigger functions
CREATE OR REPLACE FUNCTION private.is_active_user()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = (SELECT auth.uid()) AND p.is_active = true
  );
$function$


CREATE OR REPLACE FUNCTION private.is_manager()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from public.profiles p
    where p.id = (select auth.uid())
      and p.role = 'manager'
      and p.is_active = true
  );
$function$


CREATE OR REPLACE FUNCTION private.has_client_access(p_client_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT private.is_active_user() AND (
    private.is_manager()
    OR EXISTS (
      SELECT 1 FROM public.clients c
      WHERE c.id = p_client_id AND c.owner_id = (SELECT auth.uid())
    )
    OR EXISTS (
      SELECT 1 FROM public.client_collaborators cc
      WHERE cc.client_id = p_client_id AND cc.user_id = (SELECT auth.uid())
    )
  );
$function$


CREATE OR REPLACE FUNCTION private.can_manage_client(p_client_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT private.is_active_user() AND (
    private.is_manager()
    OR EXISTS (
      SELECT 1 FROM public.clients c
      WHERE c.id = p_client_id AND c.owner_id = (SELECT auth.uid())
    )
  );
$function$


CREATE OR REPLACE FUNCTION private.consume_adviser_activation_code(p_code_hash text, p_phone text)
 RETURNS TABLE(invite_id uuid, invite_full_name text, invite_phone text)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update private.adviser_activation_codes c
     set used_at = now()
   where c.code_hash = p_code_hash
     and c.phone = p_phone
     and c.used_at is null
     and c.revoked_at is null
     and c.expires_at > now()
  returning c.id, c.full_name, c.phone;
$function$


CREATE OR REPLACE FUNCTION public.consume_adviser_activation_code(p_code_hash text, p_phone text)
 RETURNS TABLE(invite_id uuid, invite_full_name text, invite_phone text)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select * from private.consume_adviser_activation_code(p_code_hash,p_phone);
$function$


CREATE OR REPLACE FUNCTION public.issue_adviser_activation_code(p_code_hash text, p_phone text, p_full_name text, p_created_by uuid, p_expires_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  insert into private.adviser_activation_codes(code_hash,phone,full_name,created_by,expires_at)
  values (p_code_hash,p_phone,p_full_name,p_created_by,p_expires_at)
  returning id;
$function$


CREATE OR REPLACE FUNCTION public.handle_new_auth_user()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_invite_id uuid;
  v_invite record;
begin
  -- No Auth user may receive a CRM profile merely by signing up.
  -- The only permitted path is a consumed, unexpired, phone-bound manager invite.
  begin
    v_invite_id := nullif(new.raw_user_meta_data ->> 'provisioned_by_invite', '')::uuid;
  exception
    when invalid_text_representation then
      raise exception 'Account creation requires a valid manager-issued activation code';
  end;

  if v_invite_id is null then
    raise exception 'Public account creation is disabled; a manager-issued activation code is required';
  end if;

  select c.id, c.full_name, c.phone, c.used_at, c.expires_at, c.revoked_at
    into v_invite
    from private.adviser_activation_codes c
   where c.id = v_invite_id
     and c.phone = new.phone
     and c.used_at is not null
     and c.revoked_at is null
     and c.used_at <= c.expires_at;

  if not found then
    raise exception 'Activation code is invalid, unused, expired, revoked, or bound to another phone';
  end if;

  insert into public.profiles (id, full_name, phone, role, is_active)
  values (new.id, v_invite.full_name, new.phone, 'adviser', true)
  on conflict (id) do nothing;

  return new;
end;
$function$


CREATE OR REPLACE FUNCTION public.log_client_owner_change()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if new.owner_id is distinct from old.owner_id then
    insert into public.client_owner_history(client_id, previous_owner_id, new_owner_id, changed_by)
    values (old.id, old.owner_id, new.owner_id, (select auth.uid()));
  end if;
  return new;
end;
$function$


CREATE OR REPLACE FUNCTION public.protect_profile_privileges()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if (new.role is distinct from old.role or new.is_active is distinct from old.is_active)
     and (select auth.uid()) is not null
     and not private.is_manager() then
    raise exception 'Only a manager can change account role or active status';
  end if;
  new.updated_at := now();
  return new;
end;
$function$


CREATE OR REPLACE FUNCTION public.rls_auto_enable()
 RETURNS event_trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  cmd record;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        EXECUTE format('alter table if exists %s enable row level security', cmd.object_identity);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
          RAISE;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$function$


-- 5. Row-level security
alter table private.adviser_activation_codes enable row level security;
alter table public.activities enable row level security;
alter table public.client_collaborators enable row level security;
alter table public.client_owner_history enable row level security;
alter table public.clients enable row level security;
alter table public.deal_participants enable row level security;
alter table public.followups enable row level security;
alter table public.profiles enable row level security;
alter table public.property_files enable row level security;
create policy activities_insert_actor on public.activities as permissive for INSERT to authenticated with check ((private.is_active_user() AND (actor_id = ( SELECT auth.uid() AS uid)) AND ((client_id IS NULL) OR private.has_client_access(client_id))));
create policy activities_read_actor_related_manager on public.activities as permissive for SELECT to authenticated using ((private.is_active_user() AND ((actor_id = ( SELECT auth.uid() AS uid)) OR private.is_manager() OR ((client_id IS NOT NULL) AND private.has_client_access(client_id)))));
create policy client_collaborators_delete_owner_or_manager on public.client_collaborators as permissive for DELETE to authenticated using (( SELECT private.can_manage_client(client_collaborators.client_id) AS can_manage_client));
create policy client_collaborators_insert_owner_or_manager on public.client_collaborators as permissive for INSERT to authenticated with check (( SELECT private.can_manage_client(client_collaborators.client_id) AS can_manage_client));
create policy client_collaborators_read_related on public.client_collaborators as permissive for SELECT to authenticated using (( SELECT private.has_client_access(client_collaborators.client_id) AS has_client_access));
create policy client_collaborators_update_owner_or_manager on public.client_collaborators as permissive for UPDATE to authenticated using (( SELECT private.can_manage_client(client_collaborators.client_id) AS can_manage_client)) with check (( SELECT private.can_manage_client(client_collaborators.client_id) AS can_manage_client));
create policy client_owner_history_manager_read on public.client_owner_history as permissive for SELECT to authenticated using (( SELECT private.is_manager() AS is_manager));
create policy clients_delete_owner_or_manager on public.clients as permissive for DELETE to authenticated using (private.can_manage_client(id));
create policy clients_insert_owner on public.clients as permissive for INSERT to authenticated with check ((private.is_active_user() AND (owner_id = ( SELECT auth.uid() AS uid))));
create policy clients_read_owner_collaborators_manager on public.clients as permissive for SELECT to authenticated using (( SELECT private.has_client_access(clients.id) AS has_client_access));
create policy clients_update_owner_or_manager on public.clients as permissive for UPDATE to authenticated using (private.can_manage_client(id)) with check ((private.is_active_user() AND (private.is_manager() OR (owner_id = ( SELECT auth.uid() AS uid)))));
create policy deal_participants_insert_self_or_manager on public.deal_participants as permissive for INSERT to authenticated with check ((private.is_active_user() AND ((user_id = ( SELECT auth.uid() AS uid)) OR private.is_manager()) AND (((client_id IS NOT NULL) AND private.has_client_access(client_id)) OR ((property_file_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM property_files pf
  WHERE ((pf.id = deal_participants.property_file_id) AND ((pf.owner_id = ( SELECT auth.uid() AS uid)) OR (pf.visibility = 'public'::text) OR private.is_manager()))))))));
create policy deal_participants_read_related on public.deal_participants as permissive for SELECT to authenticated using ((private.is_active_user() AND ((user_id = ( SELECT auth.uid() AS uid)) OR private.is_manager() OR ((client_id IS NOT NULL) AND private.has_client_access(client_id)) OR (EXISTS ( SELECT 1
   FROM property_files pf
  WHERE ((pf.id = deal_participants.property_file_id) AND ((pf.owner_id = ( SELECT auth.uid() AS uid)) OR (pf.visibility = 'public'::text))))))));
create policy deal_participants_update_manager_only on public.deal_participants as permissive for UPDATE to authenticated using (private.is_manager()) with check (private.is_manager());
create policy followups_delete_owner_manager on public.followups as permissive for DELETE to authenticated using ((private.is_active_user() AND ((owner_id = ( SELECT auth.uid() AS uid)) OR private.is_manager())));
create policy followups_insert_owner on public.followups as permissive for INSERT to authenticated with check ((private.is_active_user() AND (owner_id = ( SELECT auth.uid() AS uid)) AND ((client_id IS NULL) OR private.has_client_access(client_id))));
create policy followups_read_owner_manager on public.followups as permissive for SELECT to authenticated using ((private.is_active_user() AND ((owner_id = ( SELECT auth.uid() AS uid)) OR private.is_manager())));
create policy followups_update_owner_manager on public.followups as permissive for UPDATE to authenticated using ((private.is_active_user() AND ((owner_id = ( SELECT auth.uid() AS uid)) OR private.is_manager()))) with check ((private.is_active_user() AND ((owner_id = ( SELECT auth.uid() AS uid)) OR private.is_manager()) AND ((client_id IS NULL) OR private.has_client_access(client_id))));
create policy profiles_read_self_or_manager on public.profiles as permissive for SELECT to authenticated using (((id = ( SELECT auth.uid() AS uid)) OR ( SELECT private.is_manager() AS is_manager)));
create policy profiles_update_manager_only on public.profiles as permissive for UPDATE to authenticated using (( SELECT private.is_manager() AS is_manager)) with check (( SELECT private.is_manager() AS is_manager));
create policy property_files_delete_owner_manager on public.property_files as permissive for DELETE to authenticated using ((private.is_active_user() AND ((owner_id = ( SELECT auth.uid() AS uid)) OR private.is_manager())));
create policy property_files_insert_owner on public.property_files as permissive for INSERT to authenticated with check ((private.is_active_user() AND (owner_id = ( SELECT auth.uid() AS uid)) AND ((linked_client_id IS NULL) OR private.has_client_access(linked_client_id))));
create policy property_files_read_visibility_owner_manager on public.property_files as permissive for SELECT to authenticated using ((private.is_active_user() AND ((visibility = 'public'::text) OR (owner_id = ( SELECT auth.uid() AS uid)) OR private.is_manager())));
create policy property_files_update_owner_manager on public.property_files as permissive for UPDATE to authenticated using ((private.is_active_user() AND ((owner_id = ( SELECT auth.uid() AS uid)) OR private.is_manager()))) with check ((private.is_active_user() AND ((owner_id = ( SELECT auth.uid() AS uid)) OR private.is_manager()) AND ((linked_client_id IS NULL) OR private.has_client_access(linked_client_id))));

-- 6. Triggers
drop trigger if exists on_auth_user_created on auth.users; CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION handle_new_auth_user();
drop trigger if exists clients_log_owner_change on public.clients; CREATE TRIGGER clients_log_owner_change AFTER UPDATE OF owner_id ON public.clients FOR EACH ROW EXECUTE FUNCTION log_client_owner_change();
drop trigger if exists profiles_protect_privileges on public.profiles; CREATE TRIGGER profiles_protect_privileges BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION protect_profile_privileges();

-- Preserve automatic RLS for tables added by future migrations.
do $
begin
  if not exists (select 1 from pg_event_trigger where evtname = 'ensure_rls') then
    begin
      execute $cmd$
        create event trigger ensure_rls on ddl_command_end
        when tag in ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
        execute function public.rls_auto_enable()
      $cmd$;
    exception when insufficient_privilege then
      raise notice 'ensure_rls event trigger not created; enable RLS manually for future tables';
    end;
  end if;
end
$;

-- Manager-only duplicate phone warning view.
create or replace view public.manager_duplicate_client_phones
with (security_invoker = true)
as
select
  phone_normalized,
  count(*)::integer as duplicate_count,
  array_agg(id order by created_at, id) as client_ids,
  array_agg(full_name order by created_at, id) as client_names,
  array_agg(owner_id order by created_at, id) as owner_ids
from public.clients
where private.is_manager()
  and phone_normalized is not null
  and btrim(phone_normalized) <> ''
group by phone_normalized
having count(*) > 1;

revoke all on public.manager_duplicate_client_phones from anon;
grant select on public.manager_duplicate_client_phones to authenticated;

-- 7. Least-privilege grants
revoke all on all tables in schema public from anon;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant all on all tables in schema public to service_role;
revoke truncate, references, trigger on all tables in schema public from authenticated;
revoke update, delete on table public.activities from authenticated;
revoke insert, update, delete, truncate, references, trigger
  on table public.client_owner_history from authenticated;
revoke all on all tables in schema private from anon, authenticated;
grant all on table private.adviser_activation_codes to service_role;

revoke all on function private.is_active_user() from public, anon;
revoke all on function private.is_manager() from public, anon;
revoke all on function private.has_client_access(uuid) from public, anon;
revoke all on function private.can_manage_client(uuid) from public, anon;
revoke all on function private.consume_adviser_activation_code(text,text) from public, anon, authenticated;
grant execute on function private.is_active_user() to authenticated, service_role;
grant execute on function private.is_manager() to authenticated, service_role;
grant execute on function private.has_client_access(uuid) to authenticated, service_role;
grant execute on function private.can_manage_client(uuid) to authenticated, service_role;
grant execute on function private.consume_adviser_activation_code(text,text) to service_role;

revoke all on function public.issue_adviser_activation_code(text,text,text,uuid,timestamp with time zone) from public, anon, authenticated;
revoke all on function public.consume_adviser_activation_code(text,text) from public, anon, authenticated;
revoke all on function public.handle_new_auth_user() from public, anon, authenticated;
revoke all on function public.log_client_owner_change() from public, anon, authenticated;
revoke all on function public.protect_profile_privileges() from public, anon, authenticated;
revoke all on function public.rls_auto_enable() from public, anon, authenticated;
grant execute on function public.issue_adviser_activation_code(text,text,text,uuid,timestamp with time zone) to service_role;
grant execute on function public.consume_adviser_activation_code(text,text) to service_role;
grant execute on function public.handle_new_auth_user() to service_role;
grant execute on function public.log_client_owner_change() to service_role;
grant execute on function public.protect_profile_privileges() to service_role;
grant execute on function public.rls_auto_enable() to service_role;

alter default privileges in schema public revoke all on tables from anon;
alter default privileges in schema public revoke truncate, references, trigger on tables from authenticated;

-- The live project also has an 'ensure_rls' event trigger owned by postgres.
-- If the restore role can create event triggers, recreate it with:
-- CREATE EVENT TRIGGER ensure_rls ON ddl_command_end
--   WHEN TAG IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
--   EXECUTE FUNCTION public.rls_auto_enable();
