-- 018: deals created from Meeting booked are named "<Company> | Outbound Sales" (was "<Company> – Demo").
do $$
declare v text := pg_get_viewdef('analytics.hubspot_writeback_plan'::regclass, true);
begin
  if position(' – Demo' in v) > 0 then
    execute 'create or replace view analytics.hubspot_writeback_plan as ' || replace(v, ' – Demo', ' | Outbound Sales');
  end if;
end $$;
comment on view analytics.hubspot_writeback_plan is
  'What the next hubspot-sync run would write to HubSpot. Writes only happen for actions switched on in core.sync_settings (016-018).';
