-- 024: Wrong number takes a lead out of dialing (Dave, Dec 1).
--   A call logged "Wrong number" sets Lead Status WRONG_NUMBER (a new HubSpot option), which is outside the Dial
--   segment's New / Attempted to Contact / blank, so the lead stops being dialed after one wrong-number call.
--   It ranks with UNRESPONSIVE: a later real pickup (Connected) or a deal still moves the lead forward.
--   Written only once the option exists in HubSpot: switch 'wrong_number_writes' on after adding it.
-- The view logic that uses this lives in dbt (models/marts/hubspot_writeback_plan.sql).
-- Rerunnable.

create or replace function core.lead_status_rank(s text) returns int
language sql immutable as $$
    select case coalesce(s, '')
        when ''                     then 0
        when 'NEW'                  then 0
        when 'ATTEMPTED_TO_CONTACT' then 1
        when 'UNRESPONSIVE'         then 2
        when 'WRONG_NUMBER'         then 2
        when 'CONNECTED'            then 3
        when 'OPEN_DEAL'            then 4
        else 99 end
$$;

insert into core.sync_settings (setting, enabled, value, note) values
    ('wrong_number_writes', false, null, 'Set Lead Status to WRONG_NUMBER after a Wrong number call (024)')
on conflict (setting) do nothing;
