-- A lead someone picked up, or that has a deal, can never be unresponsive.
select u.lead_id
from {{ ref('unresponsive_leads') }} u
where exists (select 1 from {{ source('core', 'touches') }} t
              where t.lead_id = u.lead_id and ({{ reached_prospect('t') }} or t.touch_type = 'meeting_booked'))
   or exists (select 1 from {{ source('core', 'deals') }} d where d.first_lead_id = u.lead_id)
