-- =====================================================================
-- LotusPetal lead master database — schema v1
-- Target: Postgres 15+ (Supabase or Neon). Run top to bottom once.
--
-- Three schemas:
--   raw        files exactly as delivered (never edited)
--   core       clean, related tables (the source of truth)
--   analytics  views built on core (what dashboards read)
-- =====================================================================

create schema if not exists raw;
create schema if not exists core;
create schema if not exists analytics;


-- =====================================================================
-- RAW: every delivered row, untouched. Rebuild core from here any time.
-- =====================================================================

create table raw.lead_rows (
    list_id      text        not null,          -- file name without .csv
    file_name    text        not null,          -- incl. _accounts / _v2 suffix
    row_number   int         not null,
    row_data     jsonb       not null,          -- the whole CSV row, header -> value
    loaded_at    timestamptz not null default now(),
    primary key (file_name, row_number)
);

create table raw.signal_rows (
    file_name    text        not null,
    row_number   int         not null,
    row_data     jsonb       not null,
    loaded_at    timestamptz not null default now(),
    primary key (file_name, row_number)
);


-- =====================================================================
-- CORE: lists and companies
-- =====================================================================

-- One row per delivered list. list_id = lead_source_list.
create table core.source_lists (
    list_id            text primary key,
    source_type        text not null check (source_type in
                         ('usaspending','portal','inbound_form','event','referral','partner')),
    source_name        text not null,             -- 'List 12' or the portal's name
    schema_version     text not null,
    icp_model_version  text,
    delivered_at       date not null,
    row_count          int,
    accounts_row_count int,
    notes              text,                      -- your notes about the list, not the data team's
    created_at         timestamptz not null default now()
);

-- One row per real company. Stable facts only; facts that change live in company_snapshots.
create table core.companies (
    company_id          uuid primary key default gen_random_uuid(),
    name                text not null,
    uei                 text unique,
    domain              text,
    phone               text check (phone ~ '^\+1[0-9]{10}$'),
    state               char(2),
    time_zone           text,
    naics_code          char(6) check (naics_code ~ '^[0-9]{6}$'),
    industry            text,
    hubspot_company_id  text unique,
    first_list_id       text references core.source_lists(list_id),
    created_at          timestamptz not null default now(),
    updated_at          timestamptz not null default now()
);
create index on core.companies (domain);

-- Every key a company is known by. One alias -> exactly one company.
-- The delivery file's company_id ('EXAMPLE PAVING|NC' or a UEI) goes in as 'source_company_id'.
create table core.company_aliases (
    alias_type  text not null check (alias_type in
                  ('source_company_id','uei','domain','name_state','hubspot_company_id')),
    alias_value text not null,
    company_id  uuid not null references core.companies(company_id) on delete cascade,
    created_at  timestamptz not null default now(),
    primary key (alias_type, alias_value)
);
create index on core.company_aliases (company_id);

-- Facts that change over time, as they stood when each list was delivered.
create table core.company_snapshots (
    company_id            uuid not null references core.companies(company_id) on delete cascade,
    list_id               text not null references core.source_lists(list_id),
    employee_count        int     check (employee_count >= 0),
    contract_awards_12mo  int     check (contract_awards_12mo >= 0),
    award_value_12mo      numeric(16,2) check (award_value_12mo >= 0),
    primary_agency        text,
    primary key (company_id, list_id)
);

-- What the ICP model said, per company per list. Never overwritten:
-- a re-score under a new model is a new list delivery or a new model_version row.
create table core.icp_scores (
    company_id              uuid not null references core.companies(company_id) on delete cascade,
    list_id                 text not null references core.source_lists(list_id),
    model_version           text not null,
    icp_score               smallint check (icp_score between 0 and 100),
    icp_result              text check (icp_result in
                              ('Qualified - Verified','Qualified - Likely','Potential ICP')),
    revenue_range           text check (revenue_range in
                              ('Below $2M','$2M-$5M','$5M-$10M','$10M-$25M',
                               '$25M-$50M','$50M-$100M','Above $100M')),
    proposal_intensity      text check (proposal_intensity in ('High','Medium','Low')),
    govcon_status           text check (govcon_status in ('Confirmed','Possible','Not Confirmed')),
    operational_complexity  text check (operational_complexity in ('High','Medium','Low')),
    primary key (company_id, list_id, model_version)
);

-- Anything outside the 43 columns, one fact per row (from the _signals.csv file).
create table core.company_signals (
    signal_id    bigint generated always as identity primary key,
    company_id   uuid not null references core.companies(company_id) on delete cascade,
    signal_name  text not null,
    value        text,
    as_of        date not null,
    source       text not null,
    list_id      text references core.source_lists(list_id),
    unique (company_id, signal_name, as_of, source)
);
create index on core.company_signals (signal_name);


-- =====================================================================
-- CORE: people and how to reach them
-- =====================================================================

-- One row per real person, however many lists they appear in.
create table core.contacts (
    contact_id          uuid primary key default gen_random_uuid(),
    company_id          uuid not null references core.companies(company_id),
    first_name          text not null,
    last_name           text not null,
    job_title           text,
    job_title_source    text check (job_title_source in ('portal','apollo','both')),
    seniority           text check (seniority in
                          ('owner','c_suite','vp','director','manager','individual')),
    department          text check (department in
                          ('executive','operations','sales','business_development','proposals','other')),
    linkedin_url        text,
    owns_proposals      boolean,
    hubspot_contact_id  text unique,
    first_list_id       text references core.source_lists(list_id),
    created_at          timestamptz not null default now(),
    updated_at          timestamptz not null default now()
);
create index on core.contacts (company_id);

-- Every key a person is known by, for dedupe and for matching HubSpot/Apollo/Nooks records.
create table core.contact_identities (
    id_type     text not null check (id_type in
                  ('email','apollo_person_id','hubspot_contact_id','linkedin_url','nooks_id')),
    id_value    text not null,
    contact_id  uuid not null references core.contacts(contact_id) on delete cascade,
    created_at  timestamptz not null default now(),
    primary key (id_type, id_value)
);
create index on core.contact_identities (contact_id);

-- Emails and phones. Many per person; the CSV's email, phone_direct and phone_2 each become a row.
create table core.contact_points (
    point_id        uuid primary key default gen_random_uuid(),
    contact_id      uuid not null references core.contacts(contact_id) on delete cascade,
    kind            text not null check (kind in ('email','phone')),
    value           text not null,
    subtype         text,                          -- email_type or phone_type
    email_status    text check (email_status in ('verified','catch_all','unverified')),
    is_primary      boolean not null default false,
    enriched_at     date,
    source_list_id  text references core.source_lists(list_id),
    invalid_reason  text check (invalid_reason in ('bounced','wrong_number','disconnected','wrong_person')),
    invalidated_at  timestamptz,
    created_at      timestamptz not null default now(),
    unique (contact_id, kind, value),
    check (
        (kind = 'email'
            and value = lower(value)
            and (subtype is null or subtype in ('business','generic','personal')))
     or (kind = 'phone'
            and value ~ '^\+1[0-9]{10}$'
            and email_status is null
            and (subtype is null or subtype in
                 ('mobile','direct','company_main','shared_office','toll_free')))
    )
);
create index on core.contact_points (kind, value);
-- at most one primary email and one primary phone per person
create unique index contact_points_one_primary
    on core.contact_points (contact_id, kind) where is_primary;


-- =====================================================================
-- CORE: list membership (the bridge between a list and a person)
-- =====================================================================

-- One row per person per list = one CSV row. lead_id comes from the file.
-- contact_id is null for account-only rows (the _accounts.csv file).
create table core.list_leads (
    lead_id            text primary key,
    list_id            text not null references core.source_lists(list_id),
    row_number         int,
    company_id         uuid not null references core.companies(company_id),
    contact_id         uuid references core.contacts(contact_id),
    data_source        text check (data_source in ('apollo','other')),
    is_account_only    boolean generated always as (contact_id is null) stored,
    suppressed_reason  text check (suppressed_reason in
                         ('open_deal','customer','do_not_contact','recently_contacted',
                          'duplicate_in_list','invalid_row')),
    loaded_at          timestamptz not null default now()
);
create index on core.list_leads (list_id);
create index on core.list_leads (company_id);
create index on core.list_leads (contact_id);
-- a person appears once per list (account-only rows are exempt)
create unique index list_leads_one_per_list
    on core.list_leads (list_id, contact_id) where contact_id is not null;


-- =====================================================================
-- CORE: what happened after delivery (synced from HubSpot / Nooks / Apollo)
-- =====================================================================

-- Every touch on every channel: dials, connects, voicemails, emails, replies, meetings.
create table core.touches (
    touch_id          uuid primary key default gen_random_uuid(),
    contact_id        uuid references core.contacts(contact_id),
    company_id        uuid not null references core.companies(company_id),
    lead_id           text references core.list_leads(lead_id),   -- from HubSpot's lp_lead_id
    channel           text not null check (channel in
                        ('call','email','linkedin','sms','meeting','event','ad','other')),
    direction         text not null default 'outbound' check (direction in ('outbound','inbound')),
    touch_type        text not null check (touch_type in
                        ('dial','connect','voicemail','no_answer','wrong_number',
                         'email_sent','email_open','email_reply','email_bounce',
                         'linkedin_request','linkedin_reply',
                         'meeting_booked','meeting_held','meeting_no_show',
                         'meeting_rescheduled','meeting_canceled','other')),
    outcome           text,                    -- disposition text as the tool records it
    sdr_email         text,
    campaign_ref      text,                    -- Apollo sequence / HubSpot campaign ID, when any
    duration_sec      int check (duration_sec >= 0),
    occurred_at       timestamptz not null,
    source_system     text not null check (source_system in ('hubspot','nooks','apollo','manual')),
    source_record_id  text,                    -- the tool's own ID, so re-syncs don't duplicate
    synced_at         timestamptz not null default now(),
    unique (source_system, source_record_id)
);
create index on core.touches (lead_id);
create index on core.touches (contact_id, occurred_at);
create index on core.touches (company_id, occurred_at);
create index on core.touches (touch_type);

-- One row per HubSpot deal.
create table core.deals (
    deal_id          uuid primary key default gen_random_uuid(),
    company_id       uuid not null references core.companies(company_id),
    hubspot_deal_id  text unique,
    first_lead_id    text references core.list_leads(lead_id),     -- which list gets credit
    deal_name        text,
    acv              numeric(14,2) check (acv >= 0),
    created_at       timestamptz not null,
    closed_at        timestamptz
);
create index on core.deals (company_id);
create index on core.deals (first_lead_id);

-- Every stage a deal enters, with its timestamp. Append only; never update a row.
-- Adjust the stage list to match your HubSpot pipeline stages.
create table core.stage_events (
    event_id          bigint generated always as identity primary key,
    deal_id           uuid not null references core.deals(deal_id) on delete cascade,
    stage             text not null check (stage in
                        ('demo_scheduled','demo_completed','pilot_started','pilot_completed',
                         'msa_sent','closed_won','closed_lost')),
    entered_at        timestamptz not null,
    lost_reason       text,
    source_system     text not null default 'hubspot',
    source_record_id  text,
    unique (deal_id, stage, entered_at)
);
create index on core.stage_events (stage, entered_at);

-- Global do-not-contact list, checked on every new list before it reaches HubSpot.
create table core.suppressions (
    suppression_id  bigint generated always as identity primary key,
    kind            text not null check (kind in ('email','phone','domain','company','contact')),
    value           text not null,             -- the email, phone, domain, or the uuid as text
    reason          text not null check (reason in
                      ('unsubscribed','bounced','do_not_call','customer','competitor',
                       'requested','legal')),
    channel         text check (channel in ('email','call','all')),
    created_at      timestamptz not null default now(),
    expires_at      timestamptz,
    unique (kind, value, reason)
);


-- =====================================================================
-- ANALYTICS: starter views
-- =====================================================================

-- One row per delivered lead: what happened to it.
create view analytics.lead_funnel as
select
    ll.lead_id,
    ll.list_id,
    sl.source_type,
    sl.source_name,
    sl.delivered_at,
    ll.company_id,
    ll.contact_id,
    ll.is_account_only,
    count(t.touch_id) filter (where t.touch_type = 'dial')                     as dials,
    coalesce(bool_or(t.touch_type = 'connect'), false)                         as connected,
    coalesce(bool_or(t.touch_type = 'meeting_booked'), false)                  as meeting_booked,
    coalesce(bool_or(t.touch_type = 'meeting_held'), false)                    as meeting_held,
    coalesce(bool_or(t.touch_type = 'meeting_no_show'), false)                 as meeting_no_show,
    min(t.occurred_at)                                                         as first_touch_at,
    min(t.occurred_at) filter (where t.touch_type = 'meeting_booked')          as first_meeting_booked_at
from core.list_leads ll
join core.source_lists sl on sl.list_id = ll.list_id
left join core.touches t on t.lead_id = ll.lead_id
where ll.suppressed_reason is null
group by ll.lead_id, ll.list_id, sl.source_type, sl.source_name, sl.delivered_at,
         ll.company_id, ll.contact_id, ll.is_account_only;

-- Highest stage each deal reached.
create view analytics.deal_progress as
select
    d.deal_id,
    d.company_id,
    d.first_lead_id,
    d.acv,
    bool_or(se.stage = 'demo_completed')                       as demo_completed,
    bool_or(se.stage = 'pilot_started')                        as pilot_started,
    bool_or(se.stage = 'closed_won')                           as won,
    bool_or(se.stage = 'closed_lost')                          as lost,
    min(se.entered_at) filter (where se.stage = 'closed_won')  as won_at
from core.deals d
left join core.stage_events se on se.deal_id = d.deal_id
group by d.deal_id, d.company_id, d.first_lead_id, d.acv;

-- One row per list: how it performed from dial to close.
create view analytics.list_performance as
with leads as (
    select
        list_id, source_type, source_name, delivered_at,
        count(*)                                   as leads,
        count(*) filter (where dials > 0)          as worked,
        count(*) filter (where connected)          as connected,
        count(*) filter (where meeting_booked)     as meetings_booked,
        count(*) filter (where meeting_held)       as meetings_held,
        count(*) filter (where meeting_no_show)    as no_shows
    from analytics.lead_funnel
    group by list_id, source_type, source_name, delivered_at
),
deals as (
    select
        ll.list_id,
        count(*) filter (where dp.pilot_started)          as pilots,
        count(*) filter (where dp.won)                    as wins,
        coalesce(sum(dp.acv) filter (where dp.won), 0)    as won_acv
    from analytics.deal_progress dp
    join core.list_leads ll on ll.lead_id = dp.first_lead_id
    group by ll.list_id
)
select
    l.*,
    coalesce(d.pilots, 0)   as pilots,
    coalesce(d.wins, 0)     as wins,
    coalesce(d.won_acv, 0)  as won_acv,
    round(100.0 * l.connected       / nullif(l.worked, 0), 1)                         as connect_rate_pct,
    round(100.0 * l.meetings_booked / nullif(l.worked, 0), 1)                         as meeting_rate_pct,
    round(100.0 * l.meetings_held   / nullif(l.meetings_held + l.no_shows, 0), 1)     as show_rate_pct
from leads l
left join deals d on d.list_id = l.list_id;
