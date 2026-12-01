-- Every unsuppressed lead must have a current owner, or nobody will dial it.
select ll.lead_id, ll.list_id
from {{ source('core', 'list_leads') }} ll
where ll.suppressed_reason is null
  and not exists (select 1 from {{ source('core', 'lead_assignments') }} la
                   where la.lead_id = ll.lead_id and la.unassigned_at is null)
