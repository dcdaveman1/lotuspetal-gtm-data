-- Rep x list, so reps are compared on the same lists.
-- A conversation = a connect lasting 60+ seconds.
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
from {{ source('core', 'touches') }} t
join {{ source('core', 'reps') }} r on r.rep_id = t.rep_id
left join {{ source('core', 'list_leads') }} ll on ll.lead_id = t.lead_id
group by r.rep_id, r.full_name, ll.list_id
