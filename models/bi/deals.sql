-- bi.deals: team-facing view for Metabase (021). Read by bi_reader; no phones or emails.
with stages as (
    select deal_id,
           min(entered_at) filter (where stage = 'demo_scheduled')  as demo_scheduled_at,
           min(entered_at) filter (where stage = 'demo_no_show')    as demo_no_show_at,
           coalesce(min(entered_at) filter (where stage = 'demo_completed'),
                    min(entered_at) filter (where stage in {{ post_demo_stages() }})) as demo_completed_at,  -- 025
           min(entered_at) filter (where stage = 'pilot_scheduled') as pilot_scheduled_at,
           min(entered_at) filter (where stage = 'pilot_no_show')   as pilot_no_show_at,
           min(entered_at) filter (where stage = 'pilot_completed') as pilot_completed_at,
           min(entered_at) filter (where stage = 'msa_sent')        as msa_sent_at,
           min(entered_at) filter (where stage = 'closed_won')      as won_at,
           min(entered_at) filter (where stage = 'closed_lost')     as lost_at
      from {{ source('core', 'stage_events') }}
     group by deal_id
),
stage_order as (
    select distinct stage, stage_order from {{ source('core', 'deal_stage_map') }}
)
select d.deal_id,
       d.hubspot_deal_id,
       d.deal_name,
       co.name                                        as company,
       ll.list_id,
       sl.source_name                                 as list_name,
       r.full_name                                    as sdr,
       d.created_at,
       dp.current_stage,
       so.stage_order                                 as current_stage_order,
       dp.demo_completed, dp.demo_completed_inferred, dp.demo_no_show, dp.pilot_scheduled, dp.pilot_completed, dp.msa_sent, dp.won, dp.lost,
       s.demo_scheduled_at, s.demo_no_show_at, s.demo_completed_at, s.pilot_scheduled_at, s.pilot_no_show_at,
       s.pilot_completed_at, s.msa_sent_at, s.won_at, s.lost_at,
       d.acv,
       (d.closed_at is null)                          as is_open,
       'https://app.hubspot.com/contacts/246585940/record/0-3/' || d.hubspot_deal_id as hubspot_url
  from {{ source('core', 'deals') }} d
  join {{ ref('deal_progress') }} dp on dp.deal_id = d.deal_id
  left join stages s             on s.deal_id = d.deal_id
  left join stage_order so       on so.stage = dp.current_stage
  left join {{ source('core', 'companies') }} co    on co.company_id = d.company_id
  left join {{ source('core', 'list_leads') }} ll   on ll.lead_id = d.first_lead_id
  left join {{ source('core', 'source_lists') }} sl on sl.list_id = ll.list_id
  left join {{ source('core', 'reps') }} r          on r.rep_id = coalesce(d.sourced_by_rep_id, d.owner_rep_id)
