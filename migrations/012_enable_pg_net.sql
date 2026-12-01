-- 012: pg_net lets the database make HTTP requests. The scheduled sync (015) uses it to call the
-- hubspot-sync Edge Function. Rerunnable.
create extension if not exists pg_net with schema extensions;
