-- 010: deal stages follow the HubSpot pipeline "Outbound Sales | Demo to Contract".
-- Nine stages: Demo Scheduled, Demo No Show, Demo Completed, Pilot Scheduled, Pilot No Show,
-- Pilot Completed, MSA Sent, Contract Signed (Won), Closed/Not Moving Ahead.
--   * adds demo_no_show and pilot_no_show; renames pilot_started to pilot_scheduled
--   * core.deals gets hubspot_pipeline_id (the account has two deal pipelines)
--   * core.deal_stage_map translates HubSpot stage IDs into database stages for the sync
--   * analytics.deal_progress, list_performance and rep_scorecard are rebuilt on the new stages
-- core.deals and core.stage_events were empty when this ran. Rerunnable.

-- 1. Stages
alter table core.stage_events drop constraint if exists stage_events_stage_check;
update core.stage_events set stage = 'pilot_scheduled' where stage = 'pilot_started';
alter table core.stage_events add constraint stage_events_stage_check check (stage in (
    'demo_scheduled', 'demo_no_show', 'demo_completed',
    'pilot_scheduled', 'pilot_no_show', 'pilot_completed',
    'msa_sent', 'closed_won', 'closed_lost'));

-- 2. Which pipeline a deal is in
alter table core.deals add column if not exists hubspot_pipeline_id text;

-- 3. HubSpot stage ID -> database stage
create table if not exists core.deal_stage_map (
    hubspot_stage_id    text primary key,
    hubspot_pipeline_id text not null,
    pipeline_label      text not null,
    stage_label         text not null,
    stage               text not null check (stage in (
        'demo_scheduled', 'demo_no_show', 'demo_completed',
        'pilot_scheduled', 'pilot_no_show', 'pilot_completed',
        'msa_sent', 'closed_won', 'closed_lost')),
    stage_order         smallint not null
);
comment on table core.deal_stage_map is
  'Translates HubSpot deal stage IDs into database stages. Stages of other pipelines are not mapped yet (legacy backfill).';

insert into core.deal_stage_map (hubspot_stage_id, hubspot_pipeline_id, pipeline_label, stage_label, stage, stage_order) values
    ('4485665470', '2646531814', 'Outbound Sales | Demo to Contract', 'Demo Scheduled',          'demo_scheduled',  1),
    ('4536114890', '2646531814', 'Outbound Sales | Demo to Contract', 'Demo No Show',            'demo_no_show',    2),
    ('4485665471', '2646531814', 'Outbound Sales | Demo to Contract', 'Demo Completed',          'demo_completed',  3),
    ('4485665472', '2646531814', 'Outbound Sales | Demo to Contract', 'Pilot Scheduled',         'pilot_scheduled', 4),
    ('4536114891', '2646531814', 'Outbound Sales | Demo to Contract', 'Pilot no show',           'pilot_no_show',   5),
    ('4485665474', '2646531814', 'Outbound Sales | Demo to Contract', 'Pilot Completed',         'pilot_completed', 6),
    ('4485665475', '2646531814', 'Outbound Sales | Demo to Contract', 'MSA Sent',                'msa_sent',        7),
    ('4485665477', '2646531814', 'Outbound Sales | Demo to Contract', 'Contract Signed (Won)',   'closed_won',      8),
    ('4485665478', '2646531814', 'Outbound Sales | Demo to Contract', 'Closed/Not Moving Ahead', 'closed_lost',     9)
on conflict (hubspot_stage_id) do update set
    hubspot_pipeline_id = excluded.hubspot_pipeline_id,
    pipeline_label      = excluded.pipeline_label,
    stage_label         = excluded.stage_label,
    stage               = excluded.stage,
    stage_order         = excluded.stage_order;

-- 4. Views built on stages (dependents first)
drop view if exists analytics.list_performance;
drop view if exists analytics.rep_scorecard;
drop view if exists analytics.deal_progress;

create view analytics.deal_progress as
with ranked as (
    select se.deal_id, se.stage, se.entered_at,
           row_number() over (partition by se.deal_id order by se.entered_at desc, se.event_id desc) as rn
      from core.stage_events se
)
select
    d.deal_id,
    d.company_id,
    d.first_lead_id,
    d.hubspot_pipeline_id,
    d.acv,
    max(r.stage) filter (where r.rn = 1)                       as current_stage,
    bool_or(r.stage = 'demo_scheduled')                        as demo_scheduled,
    bool_or(r.stage = 'demo_no_show')                          as demo_no_show,
    bool_or(r.stage = 'demo_completed')                        as demo_completed,
    bool_or(r.stage = 'pilot_scheduled')                       as pilot_scheduled,
    bool_or(r.stage = 'pilot_no_show')                         as pilot_no_show,
    bool_or(r.stage = 'pilot_completed')                       as pilot_completed,
    bool_or(r.stage = 'msa_sent')                              as msa_sent,
    bool_or(r.stage = 'closed_won')                            as won,
    bool_or(r.stage = 'closed_lost')                           as lost,
    min(r.entered_at) filter (where r.stage = 'closed_won')    as won_at
from core.deals d
left join ranked r on r.deal_id = d.deal_id
group by d.deal_id, d.company_id, d.first_lead_id, d.hubspot_pipeline_id, d.acv;

create view analytics.list_performance as
with leads as (
    select list_id, source_type, source_name, delivered_at,
           count(*)                                as leads,
           count(*) filter (where dials > 0)       as worked,
           count(*) filter (where connected)       as connected,
           count(*) filter (where meeting_booked)  as meetings_booked,
           count(*) filter (where meeting_held)    as meetings_held,
           count(*) filter (where meeting_no_show) as no_shows
      from analytics.lead_funnel
     group by list_id, source_type, source_name, delivered_at
),
deals as (
    select ll.list_id,
           count(*) filter (where dp.demo_completed)       as demos_completed,
           count(*) filter (where dp.pilot_scheduled)      as pilots_scheduled,
           count(*) filter (where dp.pilot_completed)      as pilots_completed,
           count(*) filter (where dp.msa_sent)             as msas_sent,
           count(*) filter (where dp.won)                  as wins,
           coalesce(sum(dp.acv) filter (where dp.won), 0)  as won_acv
      from analytics.deal_progress dp
      join core.list_leads ll on ll.lead_id = dp.first_lead_id
     group by ll.list_id
)
select
    l.*,
    coalesce(d.demos_completed, 0)   as demos_completed,
    coalesce(d.pilots_scheduled, 0)  as pilots_scheduled,
    coalesce(d.pilots_completed, 0)  as pilots_completed,
    coalesce(d.msas_sent, 0)         as msas_sent,
    coalesce(d.wins, 0)              as wins,
    coalesce(d.won_acv, 0)           as won_acv,
    round(100.0 * l.connected       / nullif(l.worked, 0), 1)                     as connect_rate_pct,
    round(100.0 * l.meetings_booked / nullif(l.worked, 0), 1)                     as meeting_rate_pct,
    round(100.0 * l.meetings_held   / nullif(l.meetings_held + l.no_shows, 0), 1) as show_rate_pct
from leads l
left join deals d on d.list_id = l.list_id;

create view analytics.rep_scorecard as
with activity as (
    select rep_id,
           count(*) filter (where touch_type = 'dial')                           as dials,
           count(*) filter (where touch_type = 'connect')                        as connects,
           count(*) filter (where touch_type = 'connect' and duration_sec >= 60) as conversations,
           count(distinct occurred_at::date) filter (where touch_type = 'dial')  as dialing_days
      from core.touches
     where rep_id is not null
     group by rep_id
),
meetings as (
    select booked_by_rep_id as rep_id,
           count(*)                        as meetings_booked,
           count(*) filter (where held)    as meetings_held,
           count(*) filter (where no_show) as no_shows
      from analytics.rep_meetings
     where booked_by_rep_id is not null
     group by booked_by_rep_id
),
sourced as (
    select d.sourced_by_rep_id as rep_id,
           count(*) filter (where dp.pilot_scheduled)     as pilots_sourced,
           count(*) filter (where dp.won)                 as wins_sourced,
           coalesce(sum(dp.acv) filter (where dp.won), 0) as won_acv_sourced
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
    round(a.dials::numeric / nullif(a.dialing_days, 0), 0)                      as dials_per_day,
    round(100.0 * a.connects / nullif(a.dials, 0), 1)                           as connect_rate_pct,
    coalesce(m.meetings_booked, 0)  as meetings_booked,
    round(100.0 * m.meetings_booked / nullif(a.dials, 0), 2)                    as meetings_per_100_dials,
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
