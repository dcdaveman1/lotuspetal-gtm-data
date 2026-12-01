-- 019: any pickup takes a lead off the dial list (Dave, Nov 30).
--   A call logged Connected, Left live message or Meeting booked now sets Lead Status CONNECTED whatever its length,
--   so the lead leaves the Dial segment; it no longer counts toward the 6 unanswered attempts.
--   Metrics keep the 60 s rule: a "conversation" is still a connect of 60 s or longer.
--   Rebuilds the three views from 017 with that change (and 018's deal name).
create or replace view analytics.unresponsive_leads as
with cfg as (
    select max(value) filter (where setting = 'unresponsive_attempts')      as attempts,
           max(value) filter (where setting = 'unresponsive_min_days')::int as min_days
      from core.sync_settings
),
dials as (
    select t.lead_id, t.occurred_at, t.rep_id,
           row_number() over (partition by t.lead_id order by t.occurred_at) as n,
           min(t.occurred_at) over (partition by t.lead_id)                  as first_at
      from core.touches t
     where t.touch_type = 'dial' and t.lead_id is not null
),
reached as (
    select lead_id from core.touches where touch_type = 'connect' and lead_id is not null
    union
    select first_lead_id from core.deals where first_lead_id is not null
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
           count(*) filter (where t.touch_type = 'connect')      as short_connects,
           min(t.occurred_at) filter (where t.touch_type = 'dial') as first_dial_at,
           max(t.occurred_at) filter (where t.touch_type = 'dial') as last_dial_at,
           (array_agg(t.rep_id order by t.occurred_at desc) filter (where t.touch_type = 'dial'))[1] as last_rep_id
      from core.touches t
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
       k.short_connects,
       k.first_dial_at,
       k.last_dial_at,
       h.became_unresponsive_at,
       hs.properties ->> 'hs_lead_status'        as hubspot_lead_status,
       c.hubspot_contact_id
  from hit h
  join core.list_leads ll   on ll.lead_id = h.lead_id
  join counts k             on k.lead_id = h.lead_id
  left join core.contacts c   on c.contact_id = ll.contact_id
  left join core.companies co on co.company_id = ll.company_id
  left join core.reps r       on r.rep_id = k.last_rep_id
  left join raw.hubspot_records hs on hs.object_type = 'contacts' and hs.hubspot_id = c.hubspot_contact_id
 where h.lead_id not in (select lead_id from reached);

comment on view analytics.unresponsive_leads is
  'Leads dialed the set number of times over the set minimum days with no conversation or deal (017). Thresholds in core.sync_settings.';

create or replace view analytics.unresponsive_companies as
with lead_state as (
    select ll.company_id, ll.lead_id,
           exists (select 1 from core.touches t where t.lead_id = ll.lead_id and t.touch_type = 'dial')   as dialed,
           exists (select 1 from core.touches t where t.lead_id = ll.lead_id and t.touch_type = 'connect')
             or exists (select 1 from core.deals d where d.first_lead_id = ll.lead_id)                    as reached,
           exists (select 1 from analytics.unresponsive_leads u where u.lead_id = ll.lead_id)             as unresponsive
      from core.list_leads ll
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
       (select max(u.became_unresponsive_at) from analytics.unresponsive_leads u
         where u.company_id = co.company_id)           as last_became_unresponsive_at
  from lead_state s
  join core.companies co on co.company_id = s.company_id
 group by co.company_id, co.name, co.domain, co.state, co.naics_code
having count(*) filter (where s.unresponsive) > 0;

comment on view analytics.unresponsive_companies is
  'Companies with at least one unresponsive lead (017); fully_unresponsive = every delivered lead unresponsive and none reached.';

create or replace view analytics.hubspot_writeback_plan as
with lead_contacts as (
    select r.hubspot_id                      as hs_contact_id,
           r.properties ->> 'hs_lead_status' as current_status,
           r.pulled_at,
           concat_ws(' ', r.properties ->> 'firstname', r.properties ->> 'lastname') as contact_name,
           ll.lead_id
      from raw.hubspot_records r
      join core.list_leads ll on ll.lead_id = r.properties ->> 'lp_lead_id'
     where r.object_type = 'contacts'
),
status_target as (
    select lc.*,
           case
             when exists (select 1 from core.deals d
                           where d.first_lead_id = lc.lead_id and d.closed_at is null)            then 'OPEN_DEAL'
             when exists (select 1 from core.touches t
                           where t.lead_id = lc.lead_id and t.touch_type = 'connect')             then 'CONNECTED'
             when exists (select 1 from analytics.unresponsive_leads u where u.lead_id = lc.lead_id)
              and exists (select 1 from core.sync_settings s
                           where s.setting = 'unresponsive_writes' and s.enabled)                 then 'UNRESPONSIVE'
             when exists (select 1 from core.touches t
                           where t.lead_id = lc.lead_id and t.touch_type = 'dial')                then 'ATTEMPTED_TO_CONTACT'
           end as target_status
      from lead_contacts lc
),
bookings as (
    select distinct on (t.company_id)
           t.lead_id, t.source_record_id as call_id, t.occurred_at,
           c.hubspot_contact_id, co.hubspot_company_id, co.name as company_name,
           coalesce(ri.external_id,
                    (select r.properties ->> 'hubspot_owner_id' from raw.hubspot_records r
                      where r.object_type = 'contacts' and r.hubspot_id = c.hubspot_contact_id)) as owner_id
      from core.touches t
      join core.contacts  c  on c.contact_id  = t.contact_id
      join core.companies co on co.company_id = t.company_id
      left join core.rep_identities ri on ri.rep_id = t.rep_id and ri.system = 'hubspot_owner'
     where t.source_system = 'hubspot' and t.channel = 'call' and t.touch_type = 'meeting_booked'
       and t.occurred_at > now() - interval '7 days'
       and c.hubspot_contact_id is not null
       and not exists (select 1 from core.deals d
                        where d.company_id = t.company_id and d.closed_at is null
                          and d.hubspot_pipeline_id = '2646531814')
       and not exists (select 1 from raw.hubspot_records r
                        where r.object_type = 'deals'
                          and r.properties ->> 'pipeline' = '2646531814'
                          and r.properties ->> 'dealstage' not in ('4485665477', '4485665478')
                          and (   coalesce(r.associations -> 'companies' ? co.hubspot_company_id, false)
                               or coalesce(r.associations -> 'contacts'  ? c.hubspot_contact_id,  false)))
       and not exists (select 1 from core.hubspot_writes w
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
   and coalesce(st.current_status, '') in ('', 'NEW', 'ATTEMPTED_TO_CONTACT', 'UNRESPONSIVE', 'CONNECTED')
   and core.lead_status_rank(st.target_status) > core.lead_status_rank(st.current_status)
   and not exists (select 1 from core.hubspot_writes w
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
  from bookings b;

comment on view analytics.hubspot_writeback_plan is
  'What the next hubspot-sync run would write to HubSpot. Writes only happen for actions switched on in core.sync_settings (016-019).';
