-- Who currently owns each company (first open assignment wins).
select distinct on (ll.company_id)
    ll.company_id,
    co.name        as company_name,
    la.rep_id,
    r.full_name    as owner_name,
    ll.list_id     as via_list_id,
    la.assigned_at
from {{ source('core', 'lead_assignments') }} la
join {{ source('core', 'list_leads') }} ll on ll.lead_id = la.lead_id
join {{ source('core', 'companies') }}  co on co.company_id = ll.company_id
join {{ source('core', 'reps') }}       r  on r.rep_id = la.rep_id
where la.unassigned_at is null
order by ll.company_id, la.assigned_at
