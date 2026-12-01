{{ config(severity = 'warn') }}
-- A planned deal with no HubSpot owner would land unassigned: the caller isn't mapped in
-- core.rep_identities and the contact has no owner in HubSpot.
select lead_id, details
from {{ ref('hubspot_writeback_plan') }}
where action = 'create_deal' and details ->> 'hubspot_owner_id' is null
