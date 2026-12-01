-- 015: run the hubspot-sync Edge Function every 10 minutes with pg_cron (through pg_net, 012).
-- The Authorization header carries the project's anon key, which is a public key: it only lets the
-- caller start the function, and the function itself holds the HubSpot key and database access.
-- Check runs:   select * from raw.sync_runs order by run_id desc limit 20;
-- Pause:        select cron.unschedule('hubspot-sync');
-- Run now:      call the same net.http_post as below. Rerunnable.
create extension if not exists pg_cron;

do $$
begin
    if exists (select 1 from cron.job where jobname = 'hubspot-sync') then
        perform cron.unschedule('hubspot-sync');
    end if;
end $$;

select cron.schedule(
    'hubspot-sync',
    '*/10 * * * *',
    $cmd$
    select net.http_post(
        url := 'https://kojbjhbrpqkrmhtdbnnq.supabase.co/functions/v1/hubspot-sync',
        headers := jsonb_build_object(
            'Content-Type', 'application/json',
            'Authorization', 'Bearer <anon key: Project Settings -> API>'),
        body := '{}'::jsonb,
        timeout_milliseconds := 150000
    );
    $cmd$
);
