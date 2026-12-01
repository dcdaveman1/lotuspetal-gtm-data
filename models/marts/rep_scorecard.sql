-- One row per rep active in the last year: activity, meetings, show rate, what they sourced.
with activity as (
    select
        rep_id,
        count(*) filter (where touch_type = 'dial')                              as dials,
        count(*) filter (where touch_type = 'connect')                           as connects,
        count(*) filter (where touch_type = 'connect' and duration_sec >= 60)    as conversations,
        count(distinct occurred_at::date) filter (where touch_type = 'dial')     as dialing_days
    from {{ source('core', 'touches') }}
    where rep_id is not null
    group by rep_id
),
meetings as (
    select
        booked_by_rep_id as rep_id,
        count(*)                          as meetings_booked,
        count(*) filter (where held)      as meetings_held,
        count(*) filter (where no_show)   as no_shows
    from {{ ref('rep_meetings') }}
    where booked_by_rep_id is not null
    group by booked_by_rep_id
),
sourced as (
    select
        d.sourced_by_rep_id as rep_id,
        count(*) filter (where dp.pilot_scheduled)        as pilots_sourced,
        count(*) filter (where dp.won)                  as wins_sourced,
        coalesce(sum(dp.acv) filter (where dp.won), 0)  as won_acv_sourced
    from {{ source('core', 'deals') }} d
    join {{ ref('deal_progress') }} dp on dp.deal_id = d.deal_id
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
from {{ source('core', 'reps') }} r
left join activity a on a.rep_id = r.rep_id
left join meetings m on m.rep_id = r.rep_id
left join sourced  s on s.rep_id = r.rep_id
where r.ended_on is null or r.ended_on >= current_date - 365
