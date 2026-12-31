-- Enforce least privilege after baseline CRUD grants.
revoke all on all tables in schema public from anon;
grant select, insert, update, delete on all tables in schema public to authenticated;

-- These capabilities bypass or are not needed for row-scoped client access.
revoke truncate, references, trigger on all tables in schema public from authenticated;
revoke update, delete on table public.activities from authenticated;
revoke insert, update, delete, truncate, references, trigger
  on table public.client_owner_history from authenticated;

alter default privileges in schema public
  revoke all on tables from anon;
alter default privileges in schema public
  revoke truncate, references, trigger on tables from authenticated;
