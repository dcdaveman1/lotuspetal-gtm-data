-- 016: write-backs from the database to HubSpot, run by the hubspot-sync Edge Function after each pull.
--   analytics.hubspot_writeback_plan  what the next run would write (always visible, even with writes off)
--   core.sync_settings                on/off switches: lead_status_writes, deal_creation (both start off)
--   core.hubspot_writes               log of every write actually sent: what, old/new value, result
--
-- Lead Status moves forward only, from facts in the database:
--   dialed -> ATTEMPTED_TO_CONTACT; a connect of 60 s or longer -> CONNECTED; an open deal -> OPEN_DEAL.
--   Written only while the current status is blank, New, Attempted to Contact or Connected, so
--   In Progress, Open, Unqualified and Bad Timing (an SDR's own call) are never touched.
-- Deal creation: a "Meeting booked" call from the last 7 days on a delivered lead creates a deal in
--   Outbound Sales | Demo to Contract at Demo Scheduled, owned by the caller, linked to the contact and
--   company, unless that company (or contact) already has an open deal in that pipeline. One per company per run.
-- Turn on:  update core.sync_settings set enabled = true, updated_at = now() where setting = 'lead_status_writes';
-- Rerunnable.

create table if not exists core.sync_settings (
    setting     text primary key,
    enabled     boolean not null default false,
    note        text,
    updated_at  timestamptz not null default now()
);
insert into core.sync_settings (setting, enabled, note) values
    ('lead_status_writes', false, 'Set HubSpot Lead Status forward from calls and deals (016)'),
    ('deal_creation',      false, 'Create a Demo Scheduled deal for each Meeting booked call (016)')
on conflict (setting) do nothing;

create table if not exists core.hubspot_writes (
    write_id        bigserial   primary key,
    run_id          bigint      references raw.sync_runs (run_id),
    created_at      timestamptz not null default now(),
    action          text        not null check (action in ('set_lead_status', 'create_deal')),
    hubspot_object  text        not null,
    hubspot_id      text,       -- the contact updated, or the deal created
    lead_id         text        references core.list_leads (lead_id),
    details         jsonb       not null,
    status          text        not null default 'running' check (status in ('running', 'done', 'error')),
    error           text,
    finished_at     timestamptz
);
create index if not exists hubspot_writes_target_idx on core.hubspot_writes (action, hubspot_id);
comment on table core.hubspot_writes is 'Every write the sync sent to HubSpot, with old and new values and the result (016).';

alter table raw.sync_runs add column if not exists written jsonb;

create or replace function core.lead_status_rank(s text) returns int
language sql immutable as $$
    select case coalesce(s, '')
        when ''                     then 0
        when 'NEW'                  then 0
        when 'ATTEMPTED_TO_CONTACT' then 1
        when 'CONNECTED'            then 2
        when 'OPEN_DEAL'            then 3
        else 99 end
$$;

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
                           where t.lead_id = lc.lead_id and t.touch_type = 'connect'
                             and t.duration_sec >= 60)                                            then 'CONNECTED'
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
   and coalesce(st.current_status, '') in ('', 'NEW', 'ATTEMPTED_TO_CONTACT', 'CONNECTED')
   and core.lead_status_rank(st.target_status) > core.lead_status_rank(st.current_status)
   and not exists (select 1 from core.hubspot_writes w
                    where w.action = 'set_lead_status' and w.hubspot_id = st.hs_contact_id
                      and w.status = 'done' and w.details ->> 'to' = st.target_status
                      and w.created_at > st.pulled_at - interval '1 minute')
union all
select 'create_deal', 'deals', null, b.lead_id,
       jsonb_build_object('call_id', b.call_id, 'booked_at', b.occurred_at,
                          'dealname', b.company_name || ' – Demo',
                          'pipeline', '2646531814', 'dealstage', '4485665470',
                          'hubspot_owner_id', b.owner_id,
                          'contact_id', b.hubspot_contact_id, 'company_id', b.hubspot_company_id)
  from bookings b;

comment on view analytics.hubspot_writeback_plan is
  'What the next hubspot-sync run would write to HubSpot. Writes only happen for actions switched on in core.sync_settings (016).';
