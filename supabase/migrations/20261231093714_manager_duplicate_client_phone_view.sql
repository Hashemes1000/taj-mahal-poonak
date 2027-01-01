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
