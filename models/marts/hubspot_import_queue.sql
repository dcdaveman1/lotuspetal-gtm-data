-- Clean, unsuppressed people ready for HubSpot, with owner and lp_* IDs.
select
    ll.list_id,
    ll.lead_id           as lp_lead_id,
    ll.list_id           as lp_list_id,
    ll.company_id        as lp_company_id,
    c.first_name,
    c.last_name,
    c.job_title,
    e.value              as email,
    p.value              as phone,
    p.subtype            as phone_type,
    co.name              as company_name,
    co.domain            as company_domain,
    co.state             as company_state,
    r.email              as owner_email,
    ri.external_id       as hubspot_owner_id,
    c.hubspot_contact_id,
    c.state              as contact_state,
    c.time_zone
from {{ source('core', 'list_leads') }} ll
join {{ source('core', 'contacts') }}  c  on c.contact_id = ll.contact_id
join {{ source('core', 'companies') }} co on co.company_id = ll.company_id
left join {{ source('core', 'contact_points') }} e
       on e.contact_id = c.contact_id and e.kind = 'email' and e.is_primary and e.invalidated_at is null
left join {{ source('core', 'contact_points') }} p
       on p.contact_id = c.contact_id and p.kind = 'phone' and p.is_primary and p.invalidated_at is null
left join {{ source('core', 'lead_assignments') }} la
       on la.lead_id = ll.lead_id and la.unassigned_at is null
left join {{ source('core', 'reps') }} r            on r.rep_id = la.rep_id
left join {{ source('core', 'rep_identities') }} ri on ri.rep_id = r.rep_id and ri.system = 'hubspot_owner'
where ll.suppressed_reason is null
