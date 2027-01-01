
create table if not exists private.adviser_activation_codes (
  id uuid primary key default gen_random_uuid(),
  code_hash text not null unique,
  phone text not null,
  full_name text not null,
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz,
  revoked_at timestamptz,
  constraint adviser_activation_expiry_check check (expires_at > created_at)
);
alter table private.adviser_activation_codes enable row level security;
revoke all on table private.adviser_activation_codes from anon, authenticated;
grant select, insert, update, delete on table private.adviser_activation_codes to service_role;

create or replace function private.consume_adviser_activation_code(p_code_hash text, p_phone text)
returns table(invite_id uuid, invite_full_name text, invite_phone text)
language sql security definer set search_path = ''
as $$
  update private.adviser_activation_codes c set used_at = now()
   where c.code_hash = p_code_hash and c.phone = p_phone
     and c.used_at is null and c.revoked_at is null and c.expires_at > now()
  returning c.id, c.full_name, c.phone;
$$;
revoke all on function private.consume_adviser_activation_code(text,text) from public, anon, authenticated;
grant execute on function private.consume_adviser_activation_code(text,text) to service_role;

create or replace function public.consume_adviser_activation_code(p_code_hash text, p_phone text)
returns table(invite_id uuid, invite_full_name text, invite_phone text)
language sql security definer set search_path = ''
as $$
  select * from private.consume_adviser_activation_code(p_code_hash,p_phone);
$$;
revoke all on function public.consume_adviser_activation_code(text,text) from public, anon, authenticated;
grant execute on function public.consume_adviser_activation_code(text,text) to service_role;

create or replace function public.issue_adviser_activation_code(
  p_code_hash text, p_phone text, p_full_name text, p_created_by uuid, p_expires_at timestamptz
)
returns uuid
language sql security definer set search_path = ''
as $$
  insert into private.adviser_activation_codes(code_hash,phone,full_name,created_by,expires_at)
  values (p_code_hash,p_phone,p_full_name,p_created_by,p_expires_at)
  returning id;
$$;
revoke all on function public.issue_adviser_activation_code(text,text,text,uuid,timestamptz) from public, anon, authenticated;
grant execute on function public.issue_adviser_activation_code(text,text,text,uuid,timestamptz) to service_role;

create index if not exists adviser_activation_codes_pending_idx
  on private.adviser_activation_codes (expires_at)
  where used_at is null and revoked_at is null;
create index if not exists adviser_activation_codes_created_by_idx
  on private.adviser_activation_codes (created_by);
