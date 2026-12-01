{{ config(severity = 'warn') }}
-- Writes to HubSpot that failed in the last 7 days, or that started over an hour ago and never finished.
select write_id, created_at, action, status, error, details
from {{ source('core', 'hubspot_writes') }}
where created_at > now() - interval '7 days'
  and (status = 'error' or (status = 'running' and created_at < now() - interval '1 hour'))
