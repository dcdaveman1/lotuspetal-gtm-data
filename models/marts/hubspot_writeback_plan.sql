-- What the next hubspot-sync run writes to HubSpot (016-020, 024). The Edge Function reads this view by name.
-- Connected only when the prospect was reached (Connected / Meeting booked); a gatekeeper message keeps the lead dialing.
-- One Wrong number call sets WRONG_NUMBER (off until the HubSpot option exists: core.sync_settings wrong_number_writes).
-- Lead Status moves forward only; Bad Timing, Unqualified and Open are never touched; Open Deal replaces In Progress.
-- A deal is created per Meeting booked call (7 days), unless the company or contact has an open outbound deal.
-- Writes happen only for actions switched on in core.sync_settings.
with lead_contacts as (
    select r.hubspot_id                      as hs_contact_id,
           r.properties ->> 'hs_lead_status' as current_status,
           r.pulled_at,
           concat_ws(' ', r.properties ->> 'firstname', r.properties ->> 'lastname') as contact_name,
           ll.lead_id
      from {{ source('raw', 'hubspot_records') }} r
      join {{ source('core', 'list_leads') }} ll on ll.lead_id = r.properties ->> 'lp_lead_id'
     where r.object_type = 'contacts'
),
status_target as (
    select lc.*,
           case
             when exists (select 1 from {{ source('core', 'deals') }} d
                           where d.first_lead_id = lc.lead_id and d.closed_at is null)            then 'OPEN_DEAL'
             when exists (select 1 from {{ source('core', 'touches') }} t
                           where t.lead_id = lc.lead_id and {{ reached_prospect('t') }})          then 'CONNECTED'
             when exists (select 1 from {{ source('core', 'touches') }} t
                           where t.lead_id = lc.lead_id and t.touch_type = 'wrong_number')
              and exists (select 1 from {{ source('core', 'sync_settings') }} s
                           where s.setting = 'wrong_number_writes' and s.enabled)                 then 'WRONG_NUMBER'
             when exists (select 1 from {{ ref('unresponsive_leads') }} u where u.lead_id = lc.lead_id)
              and exists (select 1 from {{ source('core', 'sync_settings') }} s
                           where s.setting = 'unresponsive_writes' and s.enabled)                 then 'UNRESPONSIVE'
             when exists (select 1 from {{ source('core', 'touches') }} t
                           where t.lead_id = lc.lead_id and t.touch_type = 'dial')                then 'ATTEMPTED_TO_CONTACT'
           end as target_status
      from lead_contacts lc
),
bookings as (
    select distinct on (t.company_id)
           t.lead_id, t.source_record_id as call_id, t.occurred_at,
           c.hubspot_contact_id, co.hubspot_company_id, co.name as company_name,
           coalesce(ri.external_id,
                    (select r.properties ->> 'hubspot_owner_id' from {{ source('raw', 'hubspot_records') }} r
                      where r.object_type = 'contacts' and r.hubspot_id = c.hubspot_contact_id)) as owner_id
      from {{ source('core', 'touches') }} t
      join {{ source('core', 'contacts') }}  c  on c.contact_id  = t.contact_id
      join {{ source('core', 'companies') }} co on co.company_id = t.company_id
      left join {{ source('core', 'rep_identities') }} ri on ri.rep_id = t.rep_id and ri.system = 'hubspot_owner'
     where t.source_system = 'hubspot' and t.channel = 'call' and t.touch_type = 'meeting_booked'
       and t.occurred_at > now() - interval '7 days'
       and c.hubspot_contact_id is not null
       and not exists (select 1 from {{ source('core', 'deals') }} d
                        where d.company_id = t.company_id and d.closed_at is null
                          and d.hubspot_pipeline_id = '2646531814')
       and not exists (select 1 from {{ source('raw', 'hubspot_records') }} r
                        where r.object_type = 'deals'
                          and r.properties ->> 'pipeline' = '2646531814'
                          and r.properties ->> 'dealstage' not in ('4485665477', '4485665478')
                          and (   coalesce(r.associations -> 'companies' ? co.hubspot_company_id, false)
                               or coalesce(r.associations -> 'contacts'  ? c.hubspot_contact_id,  false)))
       and not exists (select 1 from {{ source('core', 'hubspot_writes') }} w
                        where w.action = 'create_deal' and w.status in ('running', 'done')
                          and w.details ->> 'call_id' = t.source_record_id)
     order by t.company_id, t.occurred_at
)
select 'set_lead_status'::text as action,
       'contacts'::text        as hubspot_object,
       st.hs_contact_id        as hubspot_id,
       st.lead_id,
       jsonb_build_object('contact', st.contact_name, 'from', st.current_status, 'to', st.target_status) as details
  from status_target st
 where st.target_status is not null
   and (   (    coalesce(st.current_status, '') in ('', 'NEW', 'ATTEMPTED_TO_CONTACT', 'UNRESPONSIVE', 'WRONG_NUMBER', 'CONNECTED')
            and core.lead_status_rank(st.target_status) > core.lead_status_rank(st.current_status))
        -- 020: a real deal replaces In Progress ("interested, no meeting yet"); Bad Timing, Unqualified, Open stay untouched
        or (st.target_status = 'OPEN_DEAL' and st.current_status = 'IN_PROGRESS'))
   and not exists (select 1 from {{ source('core', 'hubspot_writes') }} w
                    where w.action = 'set_lead_status' and w.hubspot_id = st.hs_contact_id
                      and w.status = 'done' and w.details ->> 'to' = st.target_status
                      and w.created_at > st.pulled_at - interval '1 minute')
union all
select 'create_deal', 'deals', null, b.lead_id,
       jsonb_build_object('call_id', b.call_id, 'booked_at', b.occurred_at,
                          'dealname', b.company_name || ' | Outbound Sales',
                          'pipeline', '2646531814', 'dealstage', '4485665470',
                          'hubspot_owner_id', b.owner_id,
                          'contact_id', b.hubspot_contact_id, 'company_id', b.hubspot_company_id)
  from bookings b
