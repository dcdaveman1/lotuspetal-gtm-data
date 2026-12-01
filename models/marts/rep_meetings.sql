-- Every booked meeting, credited to the rep who booked it, with its outcome.
select
    b.rep_id            as booked_by_rep_id,
    b.source_system,
    b.source_record_id  as meeting_id,
    b.lead_id,
    b.contact_id,
    b.occurred_at       as booked_at,
    exists (select 1 from {{ source('core', 'touches') }} o
            where o.source_system = b.source_system
              and o.source_record_id = b.source_record_id
              and o.touch_type = 'meeting_held')     as held,
    exists (select 1 from {{ source('core', 'touches') }} o
            where o.source_system = b.source_system
              and o.source_record_id = b.source_record_id
              and o.touch_type = 'meeting_no_show')  as no_show
from {{ source('core', 'touches') }} b
where b.touch_type = 'meeting_booked'
