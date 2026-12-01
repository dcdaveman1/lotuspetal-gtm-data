-- Companies with at least one unresponsive lead; fully_unresponsive = every delivered lead
-- unresponsive and none reached (017, 019).
with lead_state as (
    select ll.company_id, ll.lead_id,
           exists (select 1 from {{ source('core', 'touches') }} t where t.lead_id = ll.lead_id and t.touch_type = 'dial')   as dialed,
           exists (select 1 from {{ source('core', 'touches') }} t where t.lead_id = ll.lead_id and {{ reached_prospect('t') }})
             or exists (select 1 from {{ source('core', 'deals') }} d where d.first_lead_id = ll.lead_id)                    as reached,
           exists (select 1 from {{ ref('unresponsive_leads') }} u where u.lead_id = ll.lead_id)             as unresponsive
      from {{ source('core', 'list_leads') }} ll
     where ll.company_id is not null
)
select co.company_id,
       co.name                                         as company_name,
       co.domain,
       co.state,
       co.naics_code,
       count(*)                                        as leads_delivered,
       count(*) filter (where s.dialed)                as leads_dialed,
       count(*) filter (where s.unresponsive)          as leads_unresponsive,
       count(*) filter (where s.reached)               as leads_reached,
       count(*) filter (where not s.reached and not s.unresponsive) as leads_still_open,
       (count(*) filter (where s.reached) = 0
        and count(*) filter (where s.unresponsive) = count(*)) as fully_unresponsive,
       (select max(u.became_unresponsive_at) from {{ ref('unresponsive_leads') }} u
         where u.company_id = co.company_id)           as last_became_unresponsive_at
  from lead_state s
  join {{ source('core', 'companies') }} co on co.company_id = s.company_id
 group by co.company_id, co.name, co.domain, co.state, co.naics_code
having count(*) filter (where s.unresponsive) > 0
