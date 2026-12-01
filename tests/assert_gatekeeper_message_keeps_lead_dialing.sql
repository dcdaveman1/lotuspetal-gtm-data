-- A lead whose only pickups were gatekeeper messages (Left live message) must not be moved to Connected:
-- it stays in the Dial segment. Zero rows = pass.
select p.lead_id, p.details
from {{ ref('hubspot_writeback_plan') }} p
where p.action = 'set_lead_status'
  and p.details ->> 'to' = 'CONNECTED'
  and not exists (select 1 from {{ source('core', 'touches') }} t
                  where t.lead_id = p.lead_id and {{ reached_prospect('t') }})
