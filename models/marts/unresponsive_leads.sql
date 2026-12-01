-- Leads dialed unresponsive_attempts times over at least unresponsive_min_days days (core.sync_settings)
-- with no pickup and no deal (017, 019). Drives the UNRESPONSIVE Lead Status write-back.
with cfg as (
    select max(value) filter (where setting = 'unresponsive_attempts')      as attempts,
           max(value) filter (where setting = 'unresponsive_min_days')::int as min_days
      from {{ source('core', 'sync_settings') }}
),
dials as (
    select t.lead_id, t.occurred_at, t.rep_id,
           row_number() over (partition by t.lead_id order by t.occurred_at) as n,
           min(t.occurred_at) over (partition by t.lead_id)                  as first_at
      from {{ source('core', 'touches') }} t
     where t.touch_type = 'dial' and t.lead_id is not null
),
reached as (
    select t.lead_id from {{ source('core', 'touches') }} t where {{ reached_prospect('t') }} and t.lead_id is not null
    union
    select first_lead_id from {{ source('core', 'deals') }} where first_lead_id is not null
),
hit as (
    select d.lead_id, min(d.occurred_at) as became_unresponsive_at
      from dials d cross join cfg
     where d.n >= cfg.attempts
       and d.occurred_at >= d.first_at + make_interval(days => cfg.min_days)
     group by d.lead_id
),
counts as (
    select t.lead_id,
           count(*) filter (where t.touch_type = 'dial')         as dials,
           count(*) filter (where t.touch_type = 'no_answer')    as no_answers,
           count(*) filter (where t.touch_type = 'voicemail')    as voicemails,
           count(*) filter (where t.touch_type = 'wrong_number') as wrong_numbers,
           count(*) filter (where t.touch_type = 'connect')      as gatekeeper_messages,
           min(t.occurred_at) filter (where t.touch_type = 'dial') as first_dial_at,
           max(t.occurred_at) filter (where t.touch_type = 'dial') as last_dial_at,
           (array_agg(t.rep_id order by t.occurred_at desc) filter (where t.touch_type = 'dial'))[1] as last_rep_id
      from {{ source('core', 'touches') }} t
     where t.lead_id in (select lead_id from hit)
     group by t.lead_id
)
select ll.lead_id,
       ll.list_id,
       ll.contact_id,
       concat_ws(' ', c.first_name, c.last_name) as contact_name,
       c.job_title,
       ll.company_id,
       co.name                                   as company_name,
       co.domain,
       r.full_name                               as rep,
       k.dials,
       k.no_answers,
       k.voicemails,
       k.wrong_numbers,
       k.gatekeeper_messages,
       k.first_dial_at,
       k.last_dial_at,
       h.became_unresponsive_at,
       hs.properties ->> 'hs_lead_status'        as hubspot_lead_status,
       c.hubspot_contact_id
  from hit h
  join {{ source('core', 'list_leads') }} ll   on ll.lead_id = h.lead_id
  join counts k             on k.lead_id = h.lead_id
  left join {{ source('core', 'contacts') }} c   on c.contact_id = ll.contact_id
  left join {{ source('core', 'companies') }} co on co.company_id = ll.company_id
  left join {{ source('core', 'reps') }} r       on r.rep_id = k.last_rep_id
  left join {{ source('raw', 'hubspot_records') }} hs on hs.object_type = 'contacts' and hs.hubspot_id = c.hubspot_contact_id
 where h.lead_id not in (select lead_id from reached)
