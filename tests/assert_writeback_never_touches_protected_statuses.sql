-- The write-back must never change a status an SDR set on purpose: Bad Timing, Unqualified, Open,
-- and In Progress (which only a real deal may replace, with Open Deal). Zero rows = pass.
select hubspot_id, lead_id, details
from {{ ref('hubspot_writeback_plan') }}
where action = 'set_lead_status'
  and (   details ->> 'from' in ('BAD_TIMING', 'UNQUALIFIED', 'OPEN')
       or (details ->> 'from' = 'IN_PROGRESS' and details ->> 'to' <> 'OPEN_DEAL'))
