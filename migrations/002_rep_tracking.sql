-- =====================================================================
-- Migration 002: per-rep (SDR / AE) performance tracking
-- Run after 001_init.sql (lead_db_schema.sql).
-- =====================================================================

-- One row per person on the sales team, past and present.
create table core.reps (
    rep_id      uuid primary key default gen_random_uuid(),
    full_name   text not null,
    email       text not null unique check (email = lower(email)),
    role        text not null check (role in ('sdr','ae','founder','manager','other')),
    team        text,
    started_on  date,
    ended_on    date,                         -- set when someone leaves; never delete a rep
    created_at  timestamptz not null default now()
);

-- How each rep is identified in each tool, so synced activity resolves to one person.
create table core.rep_identities (
    system       text not null check (system in
                   ('hubspot_owner','hubspot_user','nooks','apollo','clay','microsoft')),
    external_id  text not null,
    rep_id       uuid not null references core.reps(rep_id) on delete cascade,
    primary key (system, external_id)
);
create index on core.rep_identities (rep_id);

-- Who owned each lead, and when. Reassignments add a row; nothing is overwritten.
create table core.lead_assignments (
    assignment_id  bigint generated always as identity primary key,
    lead_id        text not null references core.list_leads(lead_id) on delete cascade,
    rep_id         uuid not null references core.reps(rep_id),
    assigned_at    timestamptz not null,
    unassigned_at  timestamptz,
    reason         text,                      -- 'initial', 'rebalance', 'rep_left', ...
    check (unassigned_at is null or unassigned_at >= assigned_at)
);
create index on core.lead_assignments (rep_id, assigned_at);
-- at most one current owner per lead
create unique index lead_assignments_one_open
    on core.lead_assignments (lead_id) where unassigned_at is null;

-- Who did each touch. sdr_email stays as the raw value from the tool; rep_id is the resolved person.
alter table core.touches add column rep_id uuid references core.reps(rep_id);
create index on core.touches (rep_id, occurred_at);

-- A HubSpot meeting produces several touches (booked, then held or no-show) with the same
-- source_record_id. Allow that, so booking and outcome can be joined on the meeting's ID.
alter table core.touches drop constraint touches_source_system_source_record_id_key;
alter table core.touches add constraint touches_source_record_type_key
    unique (source_system, source_record_id, touch_type);
create index on core.touches (source_system, source_record_id);

-- Credit on deals: the SDR who sourced it, and the rep who owns (works) it.
alter table core.deals add column sourced_by_rep_id uuid references core.reps(rep_id);
alter table core.deals add column owner_rep_id      uuid references core.reps(rep_id);
create index on core.deals (sourced_by_rep_id);

-- Who moved the deal into each stage.
alter table core.stage_events add column rep_id uuid references core.reps(rep_id);


-- =====================================================================
-- ANALYTICS
-- =====================================================================

-- Every booked meeting, credited to the rep who booked it, with its outcome.
-- Show rate belongs to the booker even if someone else runs the meeting.
create view analytics.rep_meetings as
select
    b.rep_id            as booked_by_rep_id,
    b.source_system,
    b.source_record_id  as meeting_id,
    b.lead_id,
    b.contact_id,
    b.occurred_at       as booked_at,
    exists (select 1 from core.touches o
            where o.source_system = b.source_system
              and o.source_record_id = b.source_record_id
              and o.touch_type = 'meeting_held')     as held,
    exists (select 1 from core.touches o
            where o.source_system = b.source_system
              and o.source_record_id = b.source_record_id
              and o.touch_type = 'meeting_no_show')  as no_show
from core.touches b
where b.touch_type = 'meeting_booked';

-- Rep x list: compare reps on the SAME lists, since list quality differs.
-- A conversation = a connect lasting 60+ seconds (change the threshold to suit).
create view analytics.rep_by_list as
select
    r.rep_id,
    r.full_name,
    ll.list_id,
    count(*) filter (where t.touch_type = 'dial')                              as dials,
    count(*) filter (where t.touch_type = 'connect')                           as connects,
    count(*) filter (where t.touch_type = 'connect' and t.duration_sec >= 60)  as conversations,
    count(*) filter (where t.touch_type = 'meeting_booked')                    as meetings_booked,
    round(100.0 * count(*) filter (where t.touch_type = 'connect')
          / nullif(count(*) filter (where t.touch_type = 'dial'), 0), 1)       as connect_rate_pct,
    round(100.0 * count(*) filter (where t.touch_type = 'meeting_booked')
          / nullif(count(*) filter (where t.touch_type = 'connect'), 0), 1)    as meetings_per_100_connects
from core.touches t
join core.reps r on r.rep_id = t.rep_id
left join core.list_leads ll on ll.lead_id = t.lead_id
group by r.rep_id, r.full_name, ll.list_id;

-- One scorecard row per rep: activity, meetings, show rate, and what they sourced.
create view analytics.rep_scorecard as
with activity as (
    select
        rep_id,
        count(*) filter (where touch_type = 'dial')                              as dials,
        count(*) filter (where touch_type = 'connect')                           as connects,
        count(*) filter (where touch_type = 'connect' and duration_sec >= 60)    as conversations,
        count(distinct occurred_at::date) filter (where touch_type = 'dial')     as dialing_days
    from core.touches
    where rep_id is not null
    group by rep_id
),
meetings as (
    select
        booked_by_rep_id as rep_id,
        count(*)                          as meetings_booked,
        count(*) filter (where held)      as meetings_held,
        count(*) filter (where no_show)   as no_shows
    from analytics.rep_meetings
    where booked_by_rep_id is not null
    group by booked_by_rep_id
),
sourced as (
    select
        d.sourced_by_rep_id as rep_id,
        count(*) filter (where dp.pilot_started)        as pilots_sourced,
        count(*) filter (where dp.won)                  as wins_sourced,
        coalesce(sum(dp.acv) filter (where dp.won), 0)  as won_acv_sourced
    from core.deals d
    join analytics.deal_progress dp on dp.deal_id = d.deal_id
    where d.sourced_by_rep_id is not null
    group by d.sourced_by_rep_id
)
select
    r.rep_id,
    r.full_name,
    r.role,
    coalesce(a.dials, 0)            as dials,
    coalesce(a.connects, 0)         as connects,
    coalesce(a.conversations, 0)    as conversations,
    coalesce(a.dialing_days, 0)     as dialing_days,
    round(a.dials::numeric / nullif(a.dialing_days, 0), 0)                   as dials_per_day,
    round(100.0 * a.connects / nullif(a.dials, 0), 1)                        as connect_rate_pct,
    coalesce(m.meetings_booked, 0)  as meetings_booked,
    round(100.0 * m.meetings_booked / nullif(a.dials, 0), 2)                 as meetings_per_100_dials,
    coalesce(m.meetings_held, 0)    as meetings_held,
    coalesce(m.no_shows, 0)         as no_shows,
    round(100.0 * m.meetings_held / nullif(m.meetings_held + m.no_shows, 0), 1) as show_rate_pct,
    coalesce(s.pilots_sourced, 0)   as pilots_sourced,
    coalesce(s.wins_sourced, 0)     as wins_sourced,
    coalesce(s.won_acv_sourced, 0)  as won_acv_sourced
from core.reps r
left join activity a on a.rep_id = r.rep_id
left join meetings m on m.rep_id = r.rep_id
left join sourced  s on s.rep_id = r.rep_id
where r.ended_on is null or r.ended_on >= current_date - 365;
