-- A run creates at most one deal per company, so two bookings at one company can't make two deals.
select details ->> 'company_id' as hubspot_company_id, count(*) as planned_deals
from {{ ref('hubspot_writeback_plan') }}
where action = 'create_deal'
group by 1
having count(*) > 1
