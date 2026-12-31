-- Restrict Auth user provisioning to a consumed, unexpired, phone-bound manager invite.
-- This prevents public Auth sign-ups from receiving an active CRM adviser profile.
create or replace function public.handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_invite_id uuid;
  v_invite record;
begin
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
$function$;

revoke all on function public.handle_new_auth_user() from public, anon, authenticated;
grant execute on function public.handle_new_auth_user() to service_role;
