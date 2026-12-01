-- The dashboard's list numbers must equal the analytics source they are built from.
select b.list_id
from {{ ref('lists') }} b
join {{ ref('list_performance') }} lp using (list_id)
where (b.leads, b.leads_dialed, b.leads_connected, b.meetings_booked, b.meetings_held, b.wins)
   is distinct from (lp.leads, lp.worked, lp.connected, lp.meetings_booked, lp.meetings_held, lp.wins)
