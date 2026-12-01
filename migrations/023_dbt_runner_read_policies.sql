-- 023: let dbt_runner read the row-level-secured raw and core tables, then hand it the dbt-built views (finishes 022).
--   Supabase has RLS enabled on most raw/core tables with no policies: only the owner (postgres) sees rows.
--   A view reads with its owner's rights, so views owned by dbt_runner need a read policy on every such table.
--   Policies are SELECT-only and only for dbt_runner; anon/authenticated stay locked out.
--   New tables with RLS need the same policy: tests/assert_dbt_runner_can_read_rls_tables.sql fails until they have it.
-- Safety: after the hand-over, the migration compares row counts of key views against the same queries run on
-- postgres-owned copies taken just before, and aborts (rolling everything back) if anything comes back different.
-- Rerunnable.

do $$
declare t record;
begin
  for t in select n.nspname, c.relname
             from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname in ('raw', 'core') and c.relkind = 'r' and c.relrowsecurity
              and not exists (select 1 from pg_policy p where p.polrelid = c.oid and p.polname = 'dbt_runner_read') loop
    execute format('create policy dbt_runner_read on %I.%I for select to dbt_runner using (true)', t.nspname, t.relname);
  end loop;
end $$;

-- row counts before the hand-over (views still owned by postgres)
create temp table _before on commit drop as
select v.schemaname, v.viewname, 0::bigint as n from pg_views v where v.schemaname in ('analytics', 'bi');
do $$
declare r record; cnt bigint;
begin
  for r in select schemaname, viewname from _before loop
    execute format('select count(*) from %I.%I', r.schemaname, r.viewname) into cnt;
    update _before set n = cnt where schemaname = r.schemaname and viewname = r.viewname;
  end loop;
end $$;

-- hand over (dev schemas first: a view's new owner needs CREATE on its schema)
do $$
declare r record;
begin
  for r in select nspname from pg_namespace where nspname in ('dev_analytics', 'dev_bi') loop
    execute format('alter schema %I owner to dbt_runner', r.nspname);
  end loop;
  for r in select schemaname, viewname from pg_views
            where schemaname in ('analytics', 'bi', 'dev_analytics', 'dev_bi') loop
    execute format('alter view %I.%I owner to dbt_runner', r.schemaname, r.viewname);
  end loop;
end $$;

-- same counts after; any difference aborts the whole migration
do $$
declare r record; cnt bigint; bad text := '';
begin
  for r in select schemaname, viewname, n from _before loop
    execute format('select count(*) from %I.%I', r.schemaname, r.viewname) into cnt;
    if cnt <> r.n then bad := bad || format('%s.%s %s->%s; ', r.schemaname, r.viewname, r.n, cnt); end if;
  end loop;
  if bad <> '' then raise exception 'views changed after hand-over, rolling back: %', bad; end if;
end $$;
