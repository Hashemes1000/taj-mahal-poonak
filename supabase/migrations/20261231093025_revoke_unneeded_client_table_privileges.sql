-- Remove non-RLS table capabilities from client roles.
-- TRUNCATE is not filtered by row-level security; activities and ownership
-- history are append-only for authenticated users.
revoke all on all tables in schema public from anon;
revoke truncate, references, trigger on all tables in schema public from authenticated;
revoke update, delete on table public.activities from authenticated;
revoke insert, update, delete, truncate, references, trigger
  on table public.client_owner_history from authenticated;

-- Keep only the ordinary row operations needed by the mobile apps.
grant select, insert, update, delete on all tables in schema public to authenticated;

-- Apply the same restrictions to future tables created by the migration owner.
alter default privileges in schema public
  revoke all on tables from anon;
alter default privileges in schema public
  revoke truncate, references, trigger on tables from authenticated;
