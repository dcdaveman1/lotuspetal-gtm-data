-- One row per deal: its pipeline, current stage, and every stage it has reached.
-- Stages follow the HubSpot pipeline "Outbound Sales | Demo to Contract" (migration 010).
-- demo_completed is also true when the deal skipped Demo Completed but reached a stage that implies the demo
-- happened: Pilot Scheduled through Won (025), or Closed/Not Moving Ahead unless it came straight from Demo
-- No Show (026). demo_completed_inferred says which; demo_completed_at uses the later stage's time.
with ranked as (
    select
        se.deal_id, se.stage, se.entered_at,
        row_number() over (partition by se.deal_id order by se.entered_at desc, se.event_id desc) as rn,
        lag(se.stage) over (partition by se.deal_id order by se.entered_at, se.event_id) as prev_stage
    from {{ source('core', 'stage_events') }} se
)
select
    d.deal_id,
    d.company_id,
    d.first_lead_id,
    d.hubspot_pipeline_id,
    d.acv,
    max(r.stage) filter (where r.rn = 1)                       as current_stage,
    bool_or(r.stage = 'demo_scheduled')                        as demo_scheduled,
    bool_or(r.stage = 'demo_no_show')                          as demo_no_show,
    bool_or(r.stage = 'demo_completed' or {{ implies_demo('r.stage', 'r.prev_stage') }}) as demo_completed,
    not coalesce(bool_or(r.stage = 'demo_completed'), false)
        and coalesce(bool_or({{ implies_demo('r.stage', 'r.prev_stage') }}), false) as demo_completed_inferred,
    coalesce(min(r.entered_at) filter (where r.stage = 'demo_completed'),
             min(r.entered_at) filter (where {{ implies_demo('r.stage', 'r.prev_stage') }})) as demo_completed_at,
    bool_or(r.stage = 'pilot_scheduled')                       as pilot_scheduled,
    bool_or(r.stage = 'pilot_no_show')                         as pilot_no_show,
    bool_or(r.stage = 'pilot_completed')                       as pilot_completed,
    bool_or(r.stage = 'msa_sent')                              as msa_sent,
    bool_or(r.stage = 'closed_won')                            as won,
    bool_or(r.stage = 'closed_lost')                           as lost,
    min(r.entered_at) filter (where r.stage = 'closed_won')    as won_at
from {{ source('core', 'deals') }} d
left join ranked r on r.deal_id = d.deal_id
group by d.deal_id, d.company_id, d.first_lead_id, d.hubspot_pipeline_id, d.acv
