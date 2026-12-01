-- Anything that breaks one-list-one-SDR. Should always be empty
-- (tests/assert_no_ownership_conflicts.sql fails the build if it isn't).
select
    case when sl.owner_rep_id is null then 'list has no owner'
         else 'lead not with list owner' end as conflict,
    ll.list_id,
    ll.company_id,
    co.name                                  as company_name,
    string_agg(distinct r.full_name, ', ')   as reps
from {{ source('core', 'lead_assignments') }} la
join {{ source('core', 'list_leads') }}   ll on ll.lead_id = la.lead_id
join {{ source('core', 'source_lists') }} sl on sl.list_id = ll.list_id
join {{ source('core', 'companies') }}    co on co.company_id = ll.company_id
join {{ source('core', 'reps') }}         r  on r.rep_id = la.rep_id
where la.unassigned_at is null
  and la.rep_id is distinct from sl.owner_rep_id
group by ll.list_id, ll.company_id, co.name, sl.owner_rep_id
