-- 013: tables for the HubSpot -> database sync (ingestion half).
--   raw.hubspot_records  latest copy of every HubSpot record the sync pulls, exactly as the API returns it
--   raw.sync_runs        one row per sync run: when, what was fetched, what changed in core, errors
--   raw.sync_cursors     per object type, the last-modified time the next run starts from
--   core.call_outcome_map  HubSpot call outcome IDs (this portal) -> outcome codes used by the touch rules
-- Unlike CSV deliveries, API records change over time, so raw keeps the latest version of each record
-- (first_pulled_at / pulled_at show when it arrived and when it was last refreshed). Rerunnable.

create table if not exists raw.hubspot_records (
    object_type      text        not null check (object_type in ('contacts', 'companies', 'calls', 'meetings', 'deals')),
    hubspot_id       text        not null,
    properties       jsonb       not null,
    associations     jsonb       not null default '{}'::jsonb,   -- {"contacts": ["123"], "companies": ["456"]}
    hs_lastmodified  timestamptz,
    first_pulled_at  timestamptz not null default now(),
    pulled_at        timestamptz not null default now(),
    primary key (object_type, hubspot_id)
);
create index if not exists hubspot_records_modified_idx on raw.hubspot_records (object_type, hs_lastmodified);
comment on table raw.hubspot_records is
  'Latest copy of each HubSpot record pulled by the hubspot-sync Edge Function, as returned by the API (013).';

create table if not exists raw.sync_runs (
    run_id       bigserial   primary key,
    started_at   timestamptz not null default now(),
    finished_at  timestamptz,
    status       text        not null default 'running' check (status in ('running', 'ok', 'error')),
    fetched      jsonb,        -- records pulled per object type
    applied      jsonb,        -- rows changed in core by core.apply_hubspot_sync()
    error        text
);
comment on table raw.sync_runs is 'One row per hubspot-sync run (013).';

create table if not exists raw.sync_cursors (
    object_type    text        primary key,
    last_modified  timestamptz not null,
    updated_at     timestamptz not null default now()
);
comment on table raw.sync_cursors is
  'Where the next hubspot-sync run starts, per object type. Delete a row to re-pull that object type from scratch (013).';

create table if not exists core.call_outcome_map (
    hubspot_outcome_id text primary key,
    label              text not null,
    outcome            text not null check (outcome in ('busy', 'connected', 'left_live_message', 'left_voicemail',
                                                         'meeting_booked', 'no_answer', 'wrong_number'))
);
comment on table core.call_outcome_map is
  'HubSpot call outcome (hs_call_disposition) IDs for this portal and the outcome code the touch rules use (013).';

insert into core.call_outcome_map (hubspot_outcome_id, label, outcome) values
    ('9d9162e7-6cf3-4944-bf63-4dff82258764', 'Busy',              'busy'),
    ('f240bbac-87c9-4f6e-bf70-924b57d47db7', 'Connected',         'connected'),
    ('a4c4c377-d246-4b32-a13b-75a56a4cd0ff', 'Left live message', 'left_live_message'),
    ('b2cf5968-551e-4856-9783-52b3da59a7d0', 'Left voicemail',    'left_voicemail'),
    ('2e7360c1-6b71-40e9-ab2b-30ae98a4678c', 'Meeting booked',    'meeting_booked'),
    ('73a0d17f-1163-4015-bdd5-ec830791da20', 'No answer',         'no_answer'),
    ('17b47fee-58de-441e-a44c-c6300d46f273', 'Wrong number',      'wrong_number')
on conflict (hubspot_outcome_id) do update set label = excluded.label, outcome = excluded.outcome;
