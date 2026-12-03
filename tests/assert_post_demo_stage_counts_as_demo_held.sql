-- A list deal that reached a stage implying the demo happened (Pilot Scheduled through Won, or Closed/Not
-- Moving Ahead not straight from Demo No Show) must count as a completed demo, both on the deal
-- (deal_progress.demo_completed) and as a meeting held for the lead (core.touches, from the sync). (025, 026)
select d.deal_id, d.deal_name, dp.demo_completed,
       exists (select 1 from {{ source('core', 'touches') }} t
                where t.lead_id = d.first_lead_id and t.touch_type = 'meeting_held') as has_held_touch
  from {{ source('core', 'deals') }} d
  join {{ ref('deal_progress') }} dp on dp.deal_id = d.deal_id
 where d.first_lead_id is not null
   and exists (select 1
                 from (select se.stage, lag(se.stage) over (order by se.entered_at, se.event_id) as prev_stage
                         from {{ source('core', 'stage_events') }} se
                        where se.deal_id = d.deal_id) e
                where {{ implies_demo('e.stage', 'e.prev_stage') }})
   and (not dp.demo_completed
        or not exists (select 1 from {{ source('core', 'touches') }} t
                        where t.lead_id = d.first_lead_id and t.touch_type = 'meeting_held'))
