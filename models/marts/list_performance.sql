-- One row per list: how it performed from dial to close.
with leads as (
    select
        list_id, source_type, source_name, delivered_at,
        count(*)                                   as leads,
        count(*) filter (where dials > 0)          as worked,
        count(*) filter (where connected)          as connected,
        count(*) filter (where meeting_booked)     as meetings_booked,
        count(*) filter (where meeting_held)       as meetings_held,
        count(*) filter (where meeting_no_show)    as no_shows
    from {{ ref('lead_funnel') }}
    group by list_id, source_type, source_name, delivered_at
),
deals as (
    select
        ll.list_id,
        count(*) filter (where dp.demo_completed)         as demos_completed,
        count(*) filter (where dp.pilot_scheduled)        as pilots_scheduled,
        count(*) filter (where dp.pilot_completed)        as pilots_completed,
        count(*) filter (where dp.msa_sent)               as msas_sent,
        count(*) filter (where dp.won)                    as wins,
        coalesce(sum(dp.acv) filter (where dp.won), 0)    as won_acv
    from {{ ref('deal_progress') }} dp
    join {{ source('core', 'list_leads') }} ll on ll.lead_id = dp.first_lead_id
    group by ll.list_id
)
select
    l.*,
    coalesce(d.demos_completed, 0)   as demos_completed,
    coalesce(d.pilots_scheduled, 0)  as pilots_scheduled,
    coalesce(d.pilots_completed, 0)  as pilots_completed,
    coalesce(d.msas_sent, 0)         as msas_sent,
    coalesce(d.wins, 0)     as wins,
    coalesce(d.won_acv, 0)  as won_acv,
    round(100.0 * l.connected       / nullif(l.worked, 0), 1)                         as connect_rate_pct,
    round(100.0 * l.meetings_booked / nullif(l.worked, 0), 1)                         as meeting_rate_pct,
    round(100.0 * l.meetings_held   / nullif(l.meetings_held + l.no_shows, 0), 1)     as show_rate_pct
from leads l
left join deals d on d.list_id = l.list_id
