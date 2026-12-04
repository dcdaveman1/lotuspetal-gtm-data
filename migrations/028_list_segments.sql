-- 028: One static HubSpot segment per delivered list, kept trimmed by the sync.
--
-- HubSpot Starter allows 10 active segments, so each SDR keeps one active master segment ("Dial: [SDR]")
-- and every list gets a static segment, "<SDR name> · <list ID>", that the 10-minute sync manages:
--   - create it once the list's contacts are in HubSpot and some are workable;
--   - every run, add/remove members so it holds exactly the list's workable contacts: owner = the list's
--     SDR, LP List ID = this list, Lead Status New / Attempted to Contact / blank (the master segment's rule);
--   - rename it if the list moves to another SDR;
--   - delete it once none of the list's contacts are workable (HubSpot can restore it for 90 days).
-- The plan is the dbt model analytics.hubspot_list_segment_plan; the Edge Function carries it out and
-- logs each change in core.hubspot_writes. Off until switched on in core.sync_settings ('list_segments').

create table if not exists core.list_segments (
    segment_id       bigint generated always as identity primary key,
    list_id          text not null references core.source_lists (list_id),
    hubspot_list_id  text not null unique,
    segment_name     text not null,
    owner_rep_id     uuid references core.reps (rep_id),
    created_at       timestamptz not null default now(),
    last_synced_at   timestamptz,
    members          int,
    deleted_at       timestamptz,
    deleted_reason   text
);
comment on table core.list_segments is
    'Static HubSpot segment per delivered list, managed by hubspot-sync (028). At most one live row per list.';

-- one live segment per list; deleted ones stay as history
create unique index if not exists list_segments_one_live_per_list
    on core.list_segments (list_id) where deleted_at is null;

-- same access pattern as the other core tables (022, 023): RLS on, dbt reads through its own policy
alter table core.list_segments enable row level security;
create policy dbt_runner_read on core.list_segments for select to dbt_runner using (true);
grant select on core.list_segments to dbt_runner;
revoke all on core.list_segments from anon, authenticated;

insert into core.sync_settings (setting, enabled, value, note)
values ('list_segments', false, null,
        'Create, trim and delete one static HubSpot segment per list (028)')
on conflict (setting) do nothing;

-- the sync logs every segment change in core.hubspot_writes, like its other writes
alter table core.hubspot_writes drop constraint hubspot_writes_action_check;
alter table core.hubspot_writes add constraint hubspot_writes_action_check
    check (action = any (array['set_lead_status', 'create_deal',
                               'segment_create', 'segment_sync', 'segment_rename', 'segment_delete']));
