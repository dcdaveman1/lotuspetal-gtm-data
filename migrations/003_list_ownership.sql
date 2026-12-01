-- =====================================================================
-- Migration 003 (safe to rerun): list ownership, delivery log, load errors
-- Every step checks whether it already exists, so a partial earlier run is completed, not duplicated.
--
-- Rules this enforces:
--   * every list has exactly one owner (an SDR)
--   * every lead in a list is assigned to that owner
--   * a company actively owned by one SDR is not handed to another
-- =====================================================================


-- ---------------------------------------------------------------------
-- Delivery log: one row per file received
-- ---------------------------------------------------------------------
create table if not exists raw.deliveries (
    file_name      text primary key,                 -- e.g. 2026-11-20_usaspending_list12_accounts_v2.csv
    list_id        text not null,                    -- base list ID
    file_kind      text not null check (file_kind in ('main','accounts','signals')),
    version        int  not null default 1,          -- 2 for _v2, ...
    received_at    timestamptz not null default now(),
    row_count      int,
    content_hash   text,                             -- spots the same content sent twice
    status         text not null default 'received'
                     check (status in ('received','loaded','partially_loaded','rejected')),
    error_count    int  not null default 0,          -- rows rejected
    warning_count  int  not null default 0,          -- values dropped
    loaded_at      timestamptz,
    notes          text
);
create index if not exists deliveries_list_id_idx on raw.deliveries (list_id);

do $$ begin
    if not exists (select 1 from pg_constraint where conname = 'lead_rows_delivery_fk') then
        alter table raw.lead_rows add constraint lead_rows_delivery_fk foreign key (file_name)
            references raw.deliveries(file_name) not valid;
    end if;
end $$;

alter table raw.signal_rows add column if not exists list_id text;
do $$ begin
    if not exists (select 1 from pg_constraint where conname = 'signal_rows_delivery_fk') then
        alter table raw.signal_rows add constraint signal_rows_delivery_fk foreign key (file_name)
            references raw.deliveries(file_name) not valid;
    end if;
end $$;

-- Problems found while loading: errors reject the row, warnings drop one value.
-- This is what goes back to the data team.
create table if not exists raw.load_errors (
    error_id     bigint generated always as identity primary key,
    file_name    text not null references raw.deliveries(file_name) on delete cascade,
    row_number   int,
    lead_id      text,
    column_name  text,
    value        text,
    severity     text not null check (severity in ('error','warning')),
    problem      text not null,
    created_at   timestamptz not null default now()
);
create index if not exists load_errors_file_name_idx on raw.load_errors (file_name);


-- ---------------------------------------------------------------------
-- List ownership
-- ---------------------------------------------------------------------
alter table core.source_lists add column if not exists owner_rep_id      uuid references core.reps(rep_id);
alter table core.source_lists add column if not exists owner_assigned_at timestamptz;
create index if not exists source_lists_owner_rep_id_idx on core.source_lists (owner_rep_id);

-- 'legacy' = HubSpot history that can't be traced to a delivered list
alter table core.source_lists drop constraint if exists source_lists_source_type_check;
alter table core.source_lists add constraint source_lists_source_type_check
    check (source_type in ('usaspending','portal','inbound_form','event','referral','partner','legacy'));

-- 'owned_by_other_rep' = the company is already being worked by a different SDR
alter table core.list_leads drop constraint if exists list_leads_suppressed_reason_check;
alter table core.list_leads add constraint list_leads_suppressed_reason_check
    check (suppressed_reason in ('open_deal','customer','do_not_contact','recently_contacted',
                                 'duplicate_in_list','invalid_row','owned_by_other_rep'));


-- Move a whole list to a different SDR. Closes the old assignments, opens new ones.
--   select core.reassign_list('2026-11-20_usaspending_list12', 'priya@lotuspetal.ai');
create or replace function core.reassign_list(
    p_list_id         text,
    p_new_owner_email text,
    p_reason          text default 'reassigned'
) returns int
language plpgsql as $$
declare
    v_rep uuid;
    v_n   int;
begin
    select rep_id into v_rep from core.reps where email = lower(btrim(p_new_owner_email));
    if v_rep is null then
        raise exception 'No rep with email % in core.reps', p_new_owner_email;
    end if;

    update core.source_lists
       set owner_rep_id = v_rep, owner_assigned_at = now()
     where list_id = p_list_id;
    if not found then
        raise exception 'No list %', p_list_id;
    end if;

    update core.lead_assignments la
       set unassigned_at = now()
      from core.list_leads ll
     where ll.lead_id = la.lead_id
       and ll.list_id = p_list_id
       and la.unassigned_at is null
       and la.rep_id <> v_rep;

    insert into core.lead_assignments (lead_id, rep_id, assigned_at, reason)
    select ll.lead_id, v_rep, now(), p_reason
      from core.list_leads ll
     where ll.list_id = p_list_id
       and ll.suppressed_reason is null
       and not exists (select 1 from core.lead_assignments la
                        where la.lead_id = ll.lead_id and la.unassigned_at is null);
    get diagnostics v_n = row_count;
    return v_n;                       -- number of leads moved to the new owner
end $$;


-- ---------------------------------------------------------------------
-- ANALYTICS
-- ---------------------------------------------------------------------

-- Who currently owns each company (first open assignment wins).
create or replace view analytics.company_owners as
select distinct on (ll.company_id)
    ll.company_id,
    co.name        as company_name,
    la.rep_id,
    r.full_name    as owner_name,
    ll.list_id     as via_list_id,
    la.assigned_at
from core.lead_assignments la
join core.list_leads ll on ll.lead_id = la.lead_id
join core.companies  co on co.company_id = ll.company_id
join core.reps       r  on r.rep_id = la.rep_id
where la.unassigned_at is null
order by ll.company_id, la.assigned_at;

-- Anything that breaks the one-list-one-SDR rule. Should always be empty.
create or replace view analytics.ownership_conflicts as
-- a lead in a list assigned to someone other than the list's owner (or the list has no owner)
select
    case when sl.owner_rep_id is null then 'list has no owner'
         else 'lead not with list owner' end as conflict,
    ll.list_id,
    ll.company_id,
    co.name                     as company_name,
    string_agg(distinct r.full_name, ', ') as reps
from core.lead_assignments la
join core.list_leads   ll on ll.lead_id = la.lead_id
join core.source_lists sl on sl.list_id = ll.list_id
join core.companies    co on co.company_id = ll.company_id
join core.reps         r  on r.rep_id = la.rep_id
where la.unassigned_at is null
  and la.rep_id is distinct from sl.owner_rep_id
group by ll.list_id, ll.company_id, co.name, sl.owner_rep_id
union all
-- a company with open leads owned by more than one SDR
select
    'company with two owners',
    null,
    ll.company_id,
    co.name,
    string_agg(distinct r.full_name, ', ')
from core.lead_assignments la
join core.list_leads ll on ll.lead_id = la.lead_id
join core.companies  co on co.company_id = ll.company_id
join core.reps       r  on r.rep_id = la.rep_id
where la.unassigned_at is null
group by ll.company_id, co.name
having count(distinct la.rep_id) > 1;

-- What to import into HubSpot: clean, unsuppressed leads with owner and lp_* IDs.
-- Filter by list_id and export to CSV (DBeaver: right-click results -> Export data).
create or replace view analytics.hubspot_import_queue as
select
    ll.list_id,
    ll.lead_id           as lp_lead_id,
    ll.list_id           as lp_list_id,
    ll.company_id        as lp_company_id,
    c.first_name,
    c.last_name,
    c.job_title,
    e.value              as email,
    p.value              as phone,
    p.subtype            as phone_type,
    co.name              as company_name,
    co.domain            as company_domain,
    co.state             as company_state,
    r.email              as owner_email,
    ri.external_id       as hubspot_owner_id,
    c.hubspot_contact_id                       -- empty = not in HubSpot yet
from core.list_leads ll
join core.contacts  c  on c.contact_id = ll.contact_id
join core.companies co on co.company_id = ll.company_id
left join core.contact_points e
       on e.contact_id = c.contact_id and e.kind = 'email' and e.is_primary and e.invalidated_at is null
left join core.contact_points p
       on p.contact_id = c.contact_id and p.kind = 'phone' and p.is_primary and p.invalidated_at is null
left join core.lead_assignments la
       on la.lead_id = ll.lead_id and la.unassigned_at is null
left join core.reps r            on r.rep_id = la.rep_id
left join core.rep_identities ri on ri.rep_id = r.rep_id and ri.system = 'hubspot_owner'
where ll.suppressed_reason is null;
