{{ config(severity = 'warn') }}
-- A lead is ready for HubSpot but its owner has no HubSpot owner ID, so the import can't set Contact owner.
select lp_lead_id, owner_email
from {{ ref('hubspot_import_queue') }}
where owner_email is not null and hubspot_owner_id is null
