-- 014: core.apply_hubspot_sync() turns what the sync pulled into raw.hubspot_records into core rows.
-- Called by the hubspot-sync Edge Function after every pull; safe to run any number of times.
--
--   1. HubSpot contacts carrying an LP Lead ID -> core.contacts.hubspot_contact_id, core.companies.hubspot_company_id
--   2. HubSpot calls (outbound, on a contact that is a delivered lead) -> core.touches, one row per touch type:
--        dial            every call
--        no_answer       outcome Busy, or No answer under 30 s
--        voicemail       outcome Left voicemail, or No answer 30 s or longer
--        wrong_number    outcome Wrong number
--        connect         outcome Connected, Left live message or Meeting booked (someone picked up)
--        meeting_booked  outcome Meeting booked
--      A conversation is a connect of 60 s or longer; the views derive it from duration_sec.
--   3. Deals in a mapped pipeline (core.deal_stage_map) on a delivered lead -> core.deals, and every stage
--      the deal has entered (HubSpot's "date entered stage" properties) -> core.stage_events
--   4. Meeting outcomes from deal stages: Demo Completed -> meeting_held, Demo No Show -> meeting_no_show.
--      They share an ID with the touch that booked the meeting (the Meeting booked call), so
--      analytics.rep_meetings can follow each meeting; a deal with no booking call gets its own
--      meeting_booked touch keyed 'deal:<hubspot deal id>'.
-- Calls and deals on contacts that are not delivered leads stay in raw until the legacy backfill.

create or replace function core.hs_ts(t text) returns timestamptz
language plpgsql immutable as $$
begin
    if t is null or btrim(t) = '' then return null; end if;
    if t ~ '^[0-9]+$' then return to_timestamp(t::bigint / 1000.0); end if;
    return t::timestamptz;
exception when others then
    return null;
end $$;
comment on function core.hs_ts(text) is 'HubSpot timestamp (epoch ms or ISO 8601) -> timestamptz, null if unreadable (014).';

create or replace function core.apply_hubspot_sync() returns jsonb
language plpgsql as $$
declare
    v_out jsonb := '{}'::jsonb;
    n     int;
begin
    drop table if exists pg_temp._hs_lead, pg_temp._calls, pg_temp._deals, pg_temp._deal_meetings;

    -- HubSpot contact -> delivered lead, through the LP Lead ID stored on the HubSpot contact
    create temp table _hs_lead as
    select r.hubspot_id                        as hs_contact_id,
           r.associations -> 'companies' ->> 0 as hs_company_id,
           ll.lead_id, ll.contact_id, ll.company_id
      from raw.hubspot_records r
      join core.list_leads ll on ll.lead_id = r.properties ->> 'lp_lead_id'
     where r.object_type = 'contacts';

    -- 1. HubSpot IDs onto core contacts and companies
    update core.contacts c
       set hubspot_contact_id = h.hs_contact_id, updated_at = now()
      from _hs_lead h
     where c.contact_id = h.contact_id
       and c.hubspot_contact_id is distinct from h.hs_contact_id
       and not exists (select 1 from core.contacts x
                        where x.hubspot_contact_id = h.hs_contact_id and x.contact_id <> c.contact_id);
    get diagnostics n = row_count;
    v_out := v_out || jsonb_build_object('contacts_linked', n);

    update core.companies co
       set hubspot_company_id = h.hs_company_id, updated_at = now()
      from (select distinct on (company_id) company_id, hs_company_id
              from _hs_lead where hs_company_id is not null
             order by company_id, hs_company_id) h
     where co.company_id = h.company_id
       and co.hubspot_company_id is null
       and not exists (select 1 from core.companies x where x.hubspot_company_id = h.hs_company_id);
    get diagnostics n = row_count;
    v_out := v_out || jsonb_build_object('companies_linked', n);

    -- 2. Calls -> touches
    create temp table _calls as
    select r.hubspot_id                                              as call_id,
           core.hs_ts(r.properties ->> 'hs_timestamp')               as occurred_at,
           greatest(0, round(coalesce(nullif(r.properties ->> 'hs_call_duration', '')::numeric, 0) / 1000))::int
                                                                     as duration_sec,
           m.outcome, m.label,
           r.properties ->> 'hubspot_owner_id'                       as owner_id,
           h.lead_id, h.contact_id, h.company_id
      from raw.hubspot_records r
      join lateral (select h.*
                      from jsonb_array_elements_text(coalesce(r.associations -> 'contacts', '[]'::jsonb)) a(id)
                      join _hs_lead h on h.hs_contact_id = a.id
                     limit 1) h on true
      left join core.call_outcome_map m on m.hubspot_outcome_id = r.properties ->> 'hs_call_disposition'
     where r.object_type = 'calls'
       and coalesce(upper(r.properties ->> 'hs_call_direction'), 'OUTBOUND') = 'OUTBOUND'
       and core.hs_ts(r.properties ->> 'hs_timestamp') is not null;

    alter table _calls add column types text[];
    update _calls set types = array_remove(array[
        'dial',
        case when outcome = 'busy' or (outcome = 'no_answer' and duration_sec < 30)  then 'no_answer' end,
        case when outcome = 'left_voicemail' or (outcome = 'no_answer' and duration_sec >= 30) then 'voicemail' end,
        case when outcome = 'wrong_number' then 'wrong_number' end,
        case when outcome in ('connected', 'left_live_message', 'meeting_booked') then 'connect' end,
        case when outcome = 'meeting_booked' then 'meeting_booked' end
    ], null);

    select count(*) into n from _calls;
    v_out := v_out || jsonb_build_object('calls_on_delivered_leads', n,
        'calls_not_on_delivered_leads', (select count(*) from raw.hubspot_records where object_type = 'calls') - n);

    -- an outcome edited in HubSpot removes touch types that no longer apply
    delete from core.touches t
     using _calls c
     where t.source_system = 'hubspot' and t.channel = 'call'
       and t.source_record_id = c.call_id
       and not (t.touch_type = any (c.types));
    get diagnostics n = row_count;
    v_out := v_out || jsonb_build_object('call_touches_removed', n);

    insert into core.touches (contact_id, company_id, lead_id, channel, direction, touch_type, outcome,
                              sdr_email, duration_sec, occurred_at, source_system, source_record_id, rep_id, synced_at)
    select c.contact_id, c.company_id, c.lead_id, 'call', 'outbound', tt, c.label,
           rp.email, c.duration_sec, c.occurred_at, 'hubspot', c.call_id, ri.rep_id, now()
      from _calls c
     cross join lateral unnest(c.types) as tt
      left join core.rep_identities ri on ri.system = 'hubspot_owner' and ri.external_id = c.owner_id
      left join core.reps rp on rp.rep_id = ri.rep_id
    on conflict (source_system, source_record_id, touch_type) do update set
        contact_id   = excluded.contact_id,
        company_id   = excluded.company_id,
        lead_id      = excluded.lead_id,
        outcome      = excluded.outcome,
        sdr_email    = excluded.sdr_email,
        duration_sec = excluded.duration_sec,
        occurred_at  = excluded.occurred_at,
        rep_id       = excluded.rep_id,
        synced_at    = now()
     where (core.touches.lead_id, core.touches.outcome, core.touches.duration_sec,
            core.touches.occurred_at, core.touches.rep_id)
           is distinct from
           (excluded.lead_id, excluded.outcome, excluded.duration_sec, excluded.occurred_at, excluded.rep_id);
    get diagnostics n = row_count;
    v_out := v_out || jsonb_build_object('call_touches_written', n);

    -- 3. Deals -> core.deals + core.stage_events
    create temp table _deals as
    select r.hubspot_id                                    as hs_deal_id,
           r.properties                                    as p,
           r.properties ->> 'pipeline'                     as pipeline_id,
           r.properties ->> 'dealstage'                    as stage_id,
           nullif(r.properties ->> 'dealname', '')         as deal_name,
           nullif(regexp_replace(coalesce(r.properties ->> 'amount', ''), '[^0-9.]', '', 'g'), '')::numeric as acv,
           coalesce(core.hs_ts(r.properties ->> 'createdate'), r.hs_lastmodified, now()) as created_at,
           core.hs_ts(r.properties ->> 'closedate')        as closedate,
           r.properties ->> 'hubspot_owner_id'             as owner_id,
           nullif(r.properties ->> 'closed_lost_reason', '') as lost_reason,
           r.hs_lastmodified,
           h.lead_id, h.company_id
      from raw.hubspot_records r
      join lateral (select h.*
                      from jsonb_array_elements_text(coalesce(r.associations -> 'contacts', '[]'::jsonb)) a(id)
                      join _hs_lead h on h.hs_contact_id = a.id
                     limit 1) h on true
     where r.object_type = 'deals'
       and exists (select 1 from core.deal_stage_map m where m.hubspot_pipeline_id = r.properties ->> 'pipeline');

    insert into core.deals (company_id, hubspot_deal_id, first_lead_id, deal_name, acv, created_at, closed_at,
                            sourced_by_rep_id, owner_rep_id, hubspot_pipeline_id)
    select d.company_id, d.hs_deal_id, d.lead_id, d.deal_name, d.acv, d.created_at,
           case when m.stage in ('closed_won', 'closed_lost') then coalesce(d.closedate, d.hs_lastmodified) end,
           ri.rep_id, ri.rep_id, d.pipeline_id
      from _deals d
      left join core.deal_stage_map m on m.hubspot_stage_id = d.stage_id
      left join core.rep_identities ri on ri.system = 'hubspot_owner' and ri.external_id = d.owner_id
    on conflict (hubspot_deal_id) do update set
        company_id          = excluded.company_id,
        first_lead_id       = coalesce(core.deals.first_lead_id, excluded.first_lead_id),
        deal_name           = excluded.deal_name,
        acv                 = excluded.acv,
        closed_at           = excluded.closed_at,
        owner_rep_id        = excluded.owner_rep_id,
        sourced_by_rep_id   = coalesce(core.deals.sourced_by_rep_id, excluded.sourced_by_rep_id),
        hubspot_pipeline_id = excluded.hubspot_pipeline_id;
    get diagnostics n = row_count;
    v_out := v_out || jsonb_build_object('deals_written', n);

    insert into core.stage_events (deal_id, stage, entered_at, lost_reason, source_system, source_record_id, rep_id)
    select cd.deal_id, m.stage, s.entered_at,
           case when m.stage = 'closed_lost' then d.lost_reason end,
           'hubspot', d.hs_deal_id, cd.owner_rep_id
      from _deals d
      join core.deals cd          on cd.hubspot_deal_id = d.hs_deal_id
      join core.deal_stage_map m  on m.hubspot_pipeline_id = d.pipeline_id
     cross join lateral (select coalesce(
                core.hs_ts(d.p ->> ('hs_v2_date_entered_' || m.hubspot_stage_id)),
                core.hs_ts(d.p ->> ('hs_date_entered_'    || m.hubspot_stage_id)),
                case when m.hubspot_stage_id = d.stage_id then d.created_at end) as entered_at) s
     where s.entered_at is not null
    on conflict (deal_id, stage, entered_at) do nothing;
    get diagnostics n = row_count;
    v_out := v_out || jsonb_build_object('stage_events_added', n);

    -- 4. Meeting outcomes from deal stages, tied to the touch that booked the meeting
    create temp table _deal_meetings as
    select cd.deal_id, cd.hubspot_deal_id, cd.first_lead_id, cd.created_at, cd.owner_rep_id,
           ll.contact_id, ll.company_id,
           coalesce(bc.source_record_id, 'deal:' || cd.hubspot_deal_id) as booking_ref,
           bc.source_record_id is null                                  as needs_booking_touch
      from core.deals cd
      join core.list_leads ll on ll.lead_id = cd.first_lead_id
      left join lateral (select t.source_record_id
                           from core.touches t
                          where t.source_system = 'hubspot' and t.channel = 'call'
                            and t.touch_type = 'meeting_booked'
                            and t.lead_id = cd.first_lead_id
                            and t.occurred_at <= cd.created_at + interval '1 day'
                          order by t.occurred_at desc
                          limit 1) bc on true
     where cd.hubspot_deal_id in (select hs_deal_id from _deals);

    -- a deal that now has a booking call drops its stand-in 'deal:' touches
    delete from core.touches t
     using _deal_meetings dm
     where t.source_system = 'hubspot'
       and t.source_record_id = 'deal:' || dm.hubspot_deal_id
       and not dm.needs_booking_touch;

    insert into core.touches (contact_id, company_id, lead_id, channel, direction, touch_type, outcome,
                              sdr_email, occurred_at, source_system, source_record_id, rep_id)
    select dm.contact_id, dm.company_id, dm.first_lead_id, 'meeting', 'outbound', 'meeting_booked',
           'Deal created', rp.email, dm.created_at, 'hubspot', dm.booking_ref, dm.owner_rep_id
      from _deal_meetings dm
      left join core.reps rp on rp.rep_id = dm.owner_rep_id
     where dm.needs_booking_touch
    on conflict (source_system, source_record_id, touch_type) do nothing;

    insert into core.touches (contact_id, company_id, lead_id, channel, direction, touch_type, outcome,
                              sdr_email, occurred_at, source_system, source_record_id, rep_id)
    select dm.contact_id, dm.company_id, dm.first_lead_id, 'meeting', 'outbound',
           case se.stage when 'demo_completed' then 'meeting_held' else 'meeting_no_show' end,
           case se.stage when 'demo_completed' then 'Demo Completed' else 'Demo No Show' end,
           rp.email, min(se.entered_at), 'hubspot', dm.booking_ref, dm.owner_rep_id
      from _deal_meetings dm
      join core.stage_events se on se.deal_id = dm.deal_id and se.stage in ('demo_completed', 'demo_no_show')
      left join core.reps rp on rp.rep_id = dm.owner_rep_id
     group by dm.contact_id, dm.company_id, dm.first_lead_id, se.stage, rp.email, dm.booking_ref, dm.owner_rep_id
    on conflict (source_system, source_record_id, touch_type) do update set occurred_at = excluded.occurred_at;
    get diagnostics n = row_count;
    v_out := v_out || jsonb_build_object('meeting_outcome_touches', n);

    drop table if exists pg_temp._hs_lead, pg_temp._calls, pg_temp._deals, pg_temp._deal_meetings;
    return v_out;
end $$;
comment on function core.apply_hubspot_sync() is
  'Turns raw.hubspot_records into core touches, deals and stage events, and links HubSpot IDs. Idempotent (014).';
