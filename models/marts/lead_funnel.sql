-- One row per workable (unsuppressed) delivered lead: what happened to it.
select
    ll.lead_id,
    ll.list_id,
    sl.source_type,
    sl.source_name,
    sl.delivered_at,
    ll.company_id,
    ll.contact_id,
    ll.is_account_only,
    count(t.touch_id) filter (where t.touch_type = 'dial')                     as dials,
    coalesce(bool_or(t.touch_type = 'connect'), false)                         as connected,
    coalesce(bool_or(t.touch_type = 'meeting_booked'), false)                  as meeting_booked,
    coalesce(bool_or(t.touch_type = 'meeting_held'), false)                    as meeting_held,
    coalesce(bool_or(t.touch_type = 'meeting_no_show'), false)                 as meeting_no_show,
    min(t.occurred_at)                                                         as first_touch_at,
    min(t.occurred_at) filter (where t.touch_type = 'meeting_booked')          as first_meeting_booked_at,
    coalesce(bool_or({{ reached_prospect('t') }}), false)                       as reached_prospect,
    coalesce(bool_or(t.touch_type = 'wrong_number'), false)                    as wrong_number
from {{ source('core', 'list_leads') }} ll
join {{ source('core', 'source_lists') }} sl on sl.list_id = ll.list_id
left join {{ source('core', 'touches') }} t on t.lead_id = ll.lead_id
where ll.suppressed_reason is null
group by ll.lead_id, ll.list_id, sl.source_type, sl.source_name, sl.delivered_at,
         ll.company_id, ll.contact_id, ll.is_account_only
