-- Lead Status only moves forward: blank/New -> Attempted -> Unresponsive -> Connected -> Open Deal.
-- The one allowed jump sideways is In Progress -> Open Deal. Zero rows = pass.
select hubspot_id, lead_id, details
from {{ ref('hubspot_writeback_plan') }}
where action = 'set_lead_status'
  and not (details ->> 'from' = 'IN_PROGRESS' and details ->> 'to' = 'OPEN_DEAL')
  and core.lead_status_rank(details ->> 'to') <= core.lead_status_rank(details ->> 'from')
