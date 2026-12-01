-- Every raw/core table with row-level security needs a read policy for dbt_runner (migration 023).
-- Without one, views owned by dbt_runner silently see zero rows from that table. Zero rows = pass.
-- Fix: create policy dbt_runner_read on <schema>.<table> for select to dbt_runner using (true);
select n.nspname as schema_name, c.relname as table_name
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname in ('raw', 'core')
  and c.relkind = 'r'
  and c.relrowsecurity
  and not exists (
      select 1 from pg_policy p
      where p.polrelid = c.oid
        and p.polcmd in ('r', '*')
        and (p.polroles @> array[(select oid from pg_roles where rolname = 'dbt_runner')] or p.polroles = '{0}')
  )
