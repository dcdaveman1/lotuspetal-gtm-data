-- LotusPetal GTM dashboard: Metabase card queries (native SQL against the bi schema)
-- Each block is one Metabase question: New -> SQL query -> paste -> pick the visualization noted -> Save.
-- Optional filters use Metabase variables: [[and sdr = {{sdr}}]] is skipped when the filter is empty.
--   Set {{sdr}} and {{list_id}} as Text variables; {{start_date}} as a Date variable.
--   On the dashboard, add SDR / List / Date filters and wire them to these variables on each card.

/* =====================================================================
   TAB 1  LISTS
   ===================================================================== */

-- 1. List scoreboard                                        Visualization: Table
select list_id, sdr, delivered_on, leads, leads_dialed, pct_dialed, dials,
       leads_connected, connect_rate_pct, conversations, meetings_booked, meeting_rate_pct,
       meetings_per_100_dials, meetings_held, no_shows, show_rate_pct,
       pilots_scheduled, msas_sent, wins, won_acv, unresponsive_leads
  from bi.lists
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 order by delivered_on desc, list_id;

-- 2. List funnel (pick one list with the List filter)       Visualization: Funnel
select step, count from (
    select 1 as ord, 'Leads delivered' as step, sum(leads)            as count from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 2, 'Leads dialed',     sum(leads_dialed)    from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 3, 'Leads connected',  sum(leads_connected) from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 4, 'Meetings booked',  sum(meetings_booked) from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 5, 'Demos held',       sum(meetings_held)   from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 6, 'Pilots scheduled', sum(pilots_scheduled) from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 7, 'MSAs sent',        sum(msas_sent)       from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 8, 'Contracts won',    sum(wins)            from bi.lists where true [[and list_id = {{list_id}}]]
) f
order by ord;

-- 3. Meetings per 100 dials by list                         Visualization: Bar (x = list_id, y = meetings_per_100_dials)
select list_id, meetings_per_100_dials, dials
  from bi.lists
 where dials > 0
   [[and sdr = {{sdr}}]]
 order by meetings_per_100_dials desc;

-- 4. Where each list's leads stand                          Visualization: Stacked bar (x = list_id, series = stage)
select list_id, stage, count(*) as leads
  from bi.leads
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by list_id, stage
 order by list_id, stage;

/* =====================================================================
   TAB 2  SDRs
   ===================================================================== */

-- 5. SDR scorecard                                          Visualization: Table
select sdr, dials, dialing_days, dials_per_day, connects, connect_rate_pct, conversations,
       meetings_booked, meetings_per_100_dials, meetings_held, no_shows, show_rate_pct,
       pilots_sourced, wins_sourced, won_acv_sourced
  from bi.sdrs
 where true [[and sdr = {{sdr}}]]
 order by meetings_booked desc, dials desc;

-- 6. SDR x list                                             Visualization: Table
select sdr, list_id, delivered_on, dials, connects, connect_rate_pct, conversations, meetings_booked
  from bi.sdr_lists
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 order by sdr, delivered_on desc;

-- 7. Meetings booked this week vs last week, per SDR        Visualization: Bar (x = sdr, series = week)
select sdr,
       case when activity_date >= date_trunc('week', current_date)::date then 'This week' else 'Last week' end as week,
       sum(meetings_booked) as meetings_booked
  from bi.daily_activity
 where activity_date >= (date_trunc('week', current_date) - interval '7 days')::date
   [[and sdr = {{sdr}}]]
 group by 1, 2
 order by 1, 2 desc;

/* =====================================================================
   TAB 3  PIPELINE
   ===================================================================== */

-- 8. Open deals by stage                                    Visualization: Bar (x = stage, y = deals)
select current_stage as stage, current_stage_order, count(*) as deals, coalesce(sum(acv), 0) as acv
  from bi.deals
 where is_open
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by 1, 2
 order by current_stage_order;

-- 9. Stage reach: how many deals got to each stage           Visualization: Funnel
select step, count from (
    select 1 as ord, 'Demo scheduled'  as step, count(*)                                     as count from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 2, 'Demo completed',  count(*) filter (where demo_completed)  from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 3, 'Pilot scheduled', count(*) filter (where pilot_scheduled) from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 4, 'Pilot completed', count(*) filter (where pilot_completed) from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 5, 'MSA sent',        count(*) filter (where msa_sent)        from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 6, 'Contract won',    count(*) filter (where won)             from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
) f
order by ord;

-- 10. Demo show rate                                        Visualization: Number (or Gauge, 0 to 100)
select round(100.0 * count(*) filter (where demo_completed)
             / nullif(count(*) filter (where demo_completed or demo_no_show), 0), 1) as show_rate_pct
  from bi.deals
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]];

-- 11. Deal list                                             Visualization: Table (set hubspot_url to display as a link)
select deal_name, sdr, list_id, current_stage, demo_scheduled_at, demo_completed_at,
       pilot_scheduled_at, msa_sent_at, won_at, acv, is_open, hubspot_url
  from bi.deals
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 order by created_at desc;

/* =====================================================================
   TAB 4  ACTIVITY
   ===================================================================== */

-- 12. Daily dials, connects and meetings                    Visualization: Line or combo (x = activity_date)
select activity_date, sum(dials) as dials, sum(connects) as connects,
       sum(conversations) as conversations, sum(meetings_booked) as meetings_booked
  from bi.daily_activity
 where true
   [[and activity_date >= {{start_date}}]]
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by 1
 order by 1;

-- 13. Outcome mix by week                                   Visualization: Stacked bar, 100% (x = week)
select date_trunc('week', activity_date)::date as week,
       sum(no_answers) as no_answer, sum(voicemails) as voicemail, sum(wrong_numbers) as wrong_number,
       sum(connects) as connect
  from bi.daily_activity
 where activity_date >= current_date - 84
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by 1
 order by 1;

-- 14. Today so far                                          Visualization: Table (or one Number card per column)
select sum(dials) as dials, sum(connects) as connects, sum(conversations) as conversations,
       sum(meetings_booked) as meetings_booked
  from bi.daily_activity
 where activity_date = (now() at time zone 'America/New_York')::date
   [[and sdr = {{sdr}}]];
