-- 022: roles for running dbt from GitHub Actions. Applied 2026-12-01; the view hand-over was finished by 023.
--   dbt_runner  NOLOGIN. Meant to own every dbt-built view, so dbt can run from a laptop and from CI alike
--               (only a view's owner can replace it; dbt profiles would set `role: dbt_runner`).
--   dbt_ci      Login for GitHub Actions (password set separately). Member of dbt_runner only.
--
-- STATUS: the roles and read grants below are applied. Handing the views to dbt_runner was applied and then
-- reverted the same morning: raw and core tables have row-level security enabled, and a view reads its tables
-- with its OWNER's rights. postgres owns those tables and is exempt; dbt_runner is not, so every analytics and
-- bi view returned 0 rows until ownership went back to postgres. The views stay owned by postgres until one of:
--   (a) RLS policies `for select to dbt_runner using (true)` on the raw and core tables dbt reads, or
--   (b) `alter role dbt_runner bypassrls;`
-- is chosen and applied; then rerun the ownership block at the bottom.
-- RESOLVED: (a) was chosen; migration 023 adds the policies and hands the views over.

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'dbt_runner') then create role dbt_runner nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'dbt_ci')     then create role dbt_ci nologin;     end if;
end $$;

grant dbt_runner to postgres;
grant dbt_runner to dbt_ci;
alter role dbt_ci set statement_timeout = '5min';

grant usage on schema raw, core to dbt_runner;
grant select on all tables in schema raw, core to dbt_runner;
alter default privileges for role postgres in schema raw, core grant select on tables to dbt_runner;
grant execute on function core.lead_status_rank(text) to dbt_runner;

grant usage, create on schema analytics, bi to dbt_runner;
grant create on database postgres to dbt_runner;

grant usage on schema bi to bi_reader;

-- NOT APPLIED until RLS is handled (see STATUS). Dev schemas first: a view's new owner needs CREATE on its schema.
-- do $$
-- declare r record;
-- begin
--   for r in select nspname from pg_namespace where nspname in ('dev_analytics', 'dev_bi') loop
--     execute format('alter schema %I owner to dbt_runner', r.nspname);
--   end loop;
--   for r in select schemaname, viewname from pg_views
--             where schemaname in ('analytics', 'bi', 'dev_analytics', 'dev_bi') loop
--     execute format('alter view %I.%I owner to dbt_runner', r.schemaname, r.viewname);
--   end loop;
-- end $$;
