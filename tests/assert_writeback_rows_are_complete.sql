-- Every planned write names what it writes to: a contact for Lead Status; a contact, company,
-- name, pipeline and stage for a deal. A missing value would make HubSpot reject or misfile it.
select action, lead_id, details
from {{ ref('hubspot_writeback_plan') }}
where (action = 'set_lead_status' and (hubspot_id is null or details ->> 'to' is null))
   or (action = 'create_deal' and (   details ->> 'contact_id' is null
                                   or details ->> 'company_id' is null
                                   or details ->> 'dealname'   is null
                                   or details ->> 'pipeline'   is distinct from '2646531814'
                                   or details ->> 'dealstage'  is distinct from '4485665470'))
