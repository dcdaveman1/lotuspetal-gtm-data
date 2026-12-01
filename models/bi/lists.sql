-- bi.lists: team-facing view for Metabase (021). Read by bi_reader; no phones or emails.
with touch_counts as (
    select ll.list_id,
           count(*) filter (where t.touch_type = 'dial')                              as dials,
           count(*) filter (where t.touch_type = 'connect' and t.duration_sec >= 60)  as conversations
      from {{ source('core', 'touches') }} t
      join {{ source('core', 'list_leads') }} ll on ll.lead_id = t.lead_id
     group by ll.list_id
),
unresponsive as (
    select list_id, count(*) as unresponsive_leads from {{ ref('unresponsive_leads') }} group by list_id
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
  from {{ ref('list_performance') }} lp
  left join {{ source('core', 'source_lists') }} sl on sl.list_id = lp.list_id
  left join {{ source('core', 'reps') }} r          on r.rep_id = sl.owner_rep_id
  left join touch_counts tc      on tc.list_id = lp.list_id
  left join unresponsive u       on u.list_id = lp.list_id
