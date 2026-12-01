-- 021: bi schema for Metabase. Curated, team-facing views over core/analytics, and a read-only role that can
--   see only this schema. Metabase connects as bi_reader; it never sees raw, core, analytics or the write-back tables.
--   Dates for activity are in America/New_York. No phone numbers or emails are exposed.
--   bi.lists          one row per delivered list: owner, funnel counts and rates
--   bi.sdrs           one row per SDR: activity and results
--   bi.sdr_lists      one row per SDR x list
--   bi.deals          one row per outbound deal: list, SDR, current stage, date each stage was entered
--   bi.daily_activity one row per day x SDR x list: dials, outcomes, connects, conversations, meetings
--   bi.leads          one row per lead: where it stands, with a link to the HubSpot record
-- The login is enabled separately so no password is stored in this file:
--   alter role bi_reader with login password '<choose one>';

create schema if not exists bi;
comment on schema bi is 'Curated views for Metabase and other BI tools (021). Read-only role: bi_reader.';

create or replace view bi.lists as
with touch_counts as (
    select ll.list_id,
           count(*) filter (where t.touch_type = 'dial')                              as dials,
           count(*) filter (where t.touch_type = 'connect' and t.duration_sec >= 60)  as conversations
      from core.touches t
      join core.list_leads ll on ll.lead_id = t.lead_id
     group by ll.list_id
),
unresponsive as (
    select list_id, count(*) as unresponsive_leads from analytics.unresponsive_leads group by list_id
)
select lp.list_id,
       lp.source_name                                   as list_name,
       lp.source_type,
       lp.delivered_at                                  as delivered_on,
       r.full_name                                      as sdr,
       lp.leads,
       lp.worked                                        as leads_dialed,
       coalesce(tc.dials, 0)                            as dials,
       lp.connected                                     as leads_connected,
       coalesce(tc.conversations, 0)                    as conversations,
       lp.meetings_booked,
       lp.meetings_held,
       lp.no_shows,
       lp.demos_completed,
       lp.pilots_scheduled,
       lp.pilots_completed,
       lp.msas_sent,
       lp.wins,
       lp.won_acv,
       coalesce(u.unresponsive_leads, 0)                as unresponsive_leads,
       round(100.0 * lp.worked / nullif(lp.leads, 0), 1)            as pct_dialed,
       lp.connect_rate_pct,
       lp.meeting_rate_pct,
       round(100.0 * lp.meetings_booked / nullif(tc.dials, 0), 2)  as meetings_per_100_dials,
       lp.show_rate_pct
  from analytics.list_performance lp
  left join core.source_lists sl on sl.list_id = lp.list_id
  left join core.reps r          on r.rep_id = sl.owner_rep_id
  left join touch_counts tc      on tc.list_id = lp.list_id
  left join unresponsive u       on u.list_id = lp.list_id;

create or replace view bi.sdrs as
select full_name as sdr, role, dials, connects, conversations, dialing_days, dials_per_day,
       connect_rate_pct, meetings_booked, meetings_per_100_dials, meetings_held, no_shows, show_rate_pct,
       pilots_sourced, wins_sourced, won_acv_sourced
  from analytics.rep_scorecard;

create or replace view bi.sdr_lists as
select rbl.full_name as sdr, rbl.list_id, sl.source_name as list_name, sl.delivered_at as delivered_on,
       rbl.dials, rbl.connects, rbl.conversations, rbl.meetings_booked, rbl.connect_rate_pct,
       rbl.meetings_per_100_connects
  from analytics.rep_by_list rbl
  left join core.source_lists sl on sl.list_id = rbl.list_id;

create or replace view bi.deals as
with stages as (
    select deal_id,
           min(entered_at) filter (where stage = 'demo_scheduled')  as demo_scheduled_at,
           min(entered_at) filter (where stage = 'demo_no_show')    as demo_no_show_at,
           min(entered_at) filter (where stage = 'demo_completed')  as demo_completed_at,
           min(entered_at) filter (where stage = 'pilot_scheduled') as pilot_scheduled_at,
           min(entered_at) filter (where stage = 'pilot_no_show')   as pilot_no_show_at,
           min(entered_at) filter (where stage = 'pilot_completed') as pilot_completed_at,
           min(entered_at) filter (where stage = 'msa_sent')        as msa_sent_at,
           min(entered_at) filter (where stage = 'closed_won')      as won_at,
           min(entered_at) filter (where stage = 'closed_lost')     as lost_at
      from core.stage_events
     group by deal_id
),
stage_order as (
    select distinct stage, stage_order from core.deal_stage_map
)
select d.deal_id,
       d.hubspot_deal_id,
       d.deal_name,
       co.name                                        as company,
       ll.list_id,
       sl.source_name                                 as list_name,
       r.full_name                                    as sdr,
       d.created_at,
       dp.current_stage,
       so.stage_order                                 as current_stage_order,
       dp.demo_completed, dp.demo_no_show, dp.pilot_scheduled, dp.pilot_completed, dp.msa_sent, dp.won, dp.lost,
       s.demo_scheduled_at, s.demo_no_show_at, s.demo_completed_at, s.pilot_scheduled_at, s.pilot_no_show_at,
       s.pilot_completed_at, s.msa_sent_at, s.won_at, s.lost_at,
       d.acv,
       (d.closed_at is null)                          as is_open,
       'https://app.hubspot.com/contacts/246585940/record/0-3/' || d.hubspot_deal_id as hubspot_url
  from core.deals d
  join analytics.deal_progress dp on dp.deal_id = d.deal_id
  left join stages s             on s.deal_id = d.deal_id
  left join stage_order so       on so.stage = dp.current_stage
  left join core.companies co    on co.company_id = d.company_id
  left join core.list_leads ll   on ll.lead_id = d.first_lead_id
  left join core.source_lists sl on sl.list_id = ll.list_id
  left join core.reps r          on r.rep_id = coalesce(d.sourced_by_rep_id, d.owner_rep_id);

create or replace view bi.daily_activity as
select (t.occurred_at at time zone 'America/New_York')::date                       as activity_date,
       r.full_name                                                                  as sdr,
       ll.list_id,
       sl.source_name                                                               as list_name,
       count(*) filter (where t.touch_type = 'dial')                                 as dials,
       count(*) filter (where t.touch_type = 'no_answer')                            as no_answers,
       count(*) filter (where t.touch_type = 'voicemail')                            as voicemails,
       count(*) filter (where t.touch_type = 'wrong_number')                         as wrong_numbers,
       count(*) filter (where t.touch_type = 'connect')                              as connects,
       count(*) filter (where t.touch_type = 'connect' and t.duration_sec >= 60)     as conversations,
       count(*) filter (where t.touch_type = 'meeting_booked')                       as meetings_booked
  from core.touches t
  left join core.reps r          on r.rep_id = t.rep_id
  left join core.list_leads ll   on ll.lead_id = t.lead_id
  left join core.source_lists sl on sl.list_id = ll.list_id
 where t.channel = 'call'
 group by 1, 2, 3, 4;

create or replace view bi.leads as
select lf.lead_id,
       lf.list_id,
       sl.source_name                                        as list_name,
       r.full_name                                           as sdr,
       co.name                                               as company,
       concat_ws(' ', c.first_name, c.last_name)             as contact,
       c.job_title,
       coalesce(c.state, co.state)                           as state,
       lf.dials,
       lf.first_touch_at                                     as first_dial_at,
       lf.connected,
       lf.meeting_booked,
       lf.meeting_held,
       (u.lead_id is not null)                               as unresponsive,
       case when lf.meeting_booked          then 'Meeting booked'
            when lf.connected               then 'Reached'
            when u.lead_id is not null      then 'Unresponsive'
            when coalesce(lf.dials, 0) > 0  then 'Attempting'
            else 'Not dialed' end                            as stage,
       hs.properties ->> 'hs_lead_status'                    as hubspot_lead_status,
       'https://app.hubspot.com/contacts/246585940/record/0-1/' || c.hubspot_contact_id as hubspot_url
  from analytics.lead_funnel lf
  left join core.source_lists sl on sl.list_id = lf.list_id
  left join core.reps r          on r.rep_id = sl.owner_rep_id
  left join core.contacts c      on c.contact_id = lf.contact_id
  left join core.companies co    on co.company_id = lf.company_id
  left join analytics.unresponsive_leads u on u.lead_id = lf.lead_id
  left join raw.hubspot_records hs on hs.object_type = 'contacts' and hs.hubspot_id = c.hubspot_contact_id;

-- read-only role for Metabase: this schema only, 30 s per query
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'bi_reader') then
    create role bi_reader nologin;
  end if;
end $$;
alter role bi_reader set statement_timeout = '30s';
alter role bi_reader set default_transaction_read_only = on;
grant usage on schema bi to bi_reader;
grant select on all tables in schema bi to bi_reader;
alter default privileges in schema bi grant select on tables to bi_reader;
revoke all on schema bi from public, anon, authenticated;
