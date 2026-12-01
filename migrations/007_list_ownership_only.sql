-- =====================================================================
-- Migration 007: one list, one SDR, so lists can be compared without the rep as a variable
-- Run after 006.
--
--   * load_list no longer holds back leads at companies another SDR owns: that removed
--     rows from a list and skewed its results. Kept as an opt-in switch
--     (p_company_exclusive => true) in case company-level ownership is wanted later.
--   * ownership_conflicts checks lists only (two SDRs at one company is acceptable).
--   * analytics.hubspot_import_file: the HubSpot import file, ready to export as is.
-- =====================================================================

-- The new argument changes the function's signature, so the old version is dropped first.
drop function if exists core.load_list(text, text, integer);

create or replace function core.load_list(
    p_list_id      text,
    p_owner_email  text default null,
    p_recent_days  int  default 90,         -- touched by anyone within this many days = recently_contacted
    p_company_exclusive boolean default false  -- true = hold back leads at companies another SDR already owns
) returns table (metric text, value bigint)
language plpgsql as $$
#variable_conflict use_column
declare
    v_owner       uuid;
    v_existing    uuid;
    v_first       record;
    r             record;
    v_company     uuid;
    v_contact     uuid;
    v_is_new      boolean;
    v_dup_lead    text;
    v_new_co      int := 0;
    v_match_co    int := 0;
    v_new_ct      int := 0;
    v_match_ct    int := 0;
begin
    -- ---------------- owner ----------------
    if not exists (select 1 from raw.deliveries
                    where list_id = p_list_id and file_kind in ('main','accounts')) then
        raise exception 'No ingested files for list %. Run raw.ingest_staged_file first.', p_list_id;
    end if;

    select owner_rep_id into v_existing from core.source_lists where list_id = p_list_id;
    if p_owner_email is not null then
        select rep_id into v_owner from core.reps where email = lower(btrim(p_owner_email));
        if v_owner is null then
            raise exception 'No rep with email % in core.reps. Add them first.', p_owner_email;
        end if;
        if v_existing is not null and v_existing <> v_owner then
            raise exception 'List % already belongs to another rep. Use core.reassign_list to move it.', p_list_id;
        end if;
    else
        v_owner := v_existing;
    end if;
    if v_owner is null then
        raise exception 'List % has no owner yet. Pass the SDR''s email as the second argument.', p_list_id;
    end if;

    -- ---------------- latest version of every row ----------------
    drop table if exists pg_temp._ll_rows, pg_temp._ll_issues, pg_temp._ll_ok,
                         pg_temp._ll_company_map, pg_temp._ll_new;

    create temp table _ll_rows as
    select distinct on (x.row_key)
           x.row_key, x.file_name, x.row_number, x.file_kind, x.row_data as d
      from (select coalesce(core.csv_val(lr.row_data, 'lead_id'), lr.file_name || '#' || lr.row_number) as row_key,
                   lr.file_name, lr.row_number, dv.file_kind, dv.version, dv.received_at, lr.row_data
              from raw.lead_rows lr
              join raw.deliveries dv on dv.file_name = lr.file_name
             where dv.list_id = p_list_id
               and dv.file_kind in ('main','accounts')) x
     order by x.row_key, x.version desc, x.received_at desc, x.row_number;

    create temp table _ll_issues (
        row_key text, file_name text, row_number int, lead_id text,
        column_name text, value text, severity text, problem text);

    delete from raw.load_errors
     where file_name in (select file_name from raw.deliveries where list_id = p_list_id);

    -- ---------------- warnings: filler text ----------------
    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           e.key, e.value, 'warning', 'filler text; treated as empty'
      from _ll_rows r, jsonb_each_text(r.d) e
     where lower(btrim(e.value)) in ('unknown','n/a','na','none','null','-','--','tbd','not found','not available');

    -- ---------------- additional phones: one by one ----------------
    -- (phone_2 / phone_2_type are still read, for files delivered before 24 Nov)
    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           'additional_phones', btrim(p.num), 'warning', 'not a 10-digit US number; that number dropped'
      from _ll_rows r
     cross join lateral unnest(string_to_array(
               coalesce(core.csv_val(r.d, 'additional_phones'), core.csv_val(r.d, 'phone_2')), ',')) as p(num)
     where btrim(p.num) <> ''
       and core.norm_phone(btrim(p.num)) is null
       and lower(btrim(p.num)) not in ('unknown','n/a','na','none','null','-','--','tbd','not found','not available');

    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           'additional_phone_types', btrim(t.typ), 'warning', 'not an allowed phone type; that type dropped'
      from _ll_rows r
     cross join lateral unnest(string_to_array(
               coalesce(core.csv_val(r.d, 'additional_phone_types'), core.csv_val(r.d, 'phone_2_type')), ',')) as t(typ)
     where btrim(t.typ) <> ''
       and lower(btrim(t.typ)) not in ('mobile','direct','company_main','shared_office','toll_free')
       and lower(btrim(t.typ)) not in ('unknown','n/a','na','none','null','-','--','tbd','not found','not available');

    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           'additional_phone_types', core.csv_val(r.d, 'additional_phone_types'), 'warning',
           'number of types does not match number of phones; types matched by position'
      from _ll_rows r
     where core.csv_val(r.d, 'additional_phones') is not null
       and core.csv_val(r.d, 'additional_phone_types') is not null
       and cardinality(string_to_array(core.csv_val(r.d, 'additional_phones'), ','))
        <> cardinality(string_to_array(core.csv_val(r.d, 'additional_phone_types'), ','));

    -- keep the valid numbers, each with the type in the same position
    update _ll_rows r set d = r.d || jsonb_build_object('_extra_phones', coalesce((
        select jsonb_agg(jsonb_build_object(
                   'phone', core.norm_phone(btrim(p.num)),
                   'type',  case when lower(btrim(t.typ)) in ('mobile','direct','company_main','shared_office','toll_free')
                                 then lower(btrim(t.typ)) end)
               order by p.ord)
          from unnest(string_to_array(
                   coalesce(core.csv_val(r.d, 'additional_phones'), core.csv_val(r.d, 'phone_2')), ','))
               with ordinality as p(num, ord)
          left join unnest(string_to_array(
                   coalesce(core.csv_val(r.d, 'additional_phone_types'), core.csv_val(r.d, 'phone_2_type')), ','))
               with ordinality as t(typ, ord) on t.ord = p.ord
         where core.norm_phone(btrim(p.num)) is not null
    ), '[]'::jsonb));

    -- ---------------- tidy what can be tidied ----------------
    update _ll_rows set d = d || jsonb_strip_nulls(jsonb_build_object(
        'email',            lower(core.csv_val(d, 'email')),
        'company_domain',   core.norm_domain(core.csv_val(d, 'company_domain')),
        'company_state',    upper(core.csv_val(d, 'company_state')),
        'contact_state',    upper(core.csv_val(d, 'contact_state')),
        'uei',              upper(core.csv_val(d, 'uei')),
        'source_type',      lower(core.csv_val(d, 'source_type')),
        'data_source',      lower(core.csv_val(d, 'data_source')),
        'job_title_source', lower(core.csv_val(d, 'job_title_source')),
        'seniority',        lower(core.csv_val(d, 'seniority')),
        'department',       lower(core.csv_val(d, 'department')),
        'owns_proposals',   lower(core.csv_val(d, 'owns_proposals')),
        'email_type',       lower(core.csv_val(d, 'email_type')),
        'email_status',     lower(core.csv_val(d, 'email_status')),
        'phone_type',       lower(core.csv_val(d, 'phone_type')),
        'phone_direct',     coalesce(core.norm_phone(core.csv_val(d, 'phone_direct')),  core.csv_val(d, 'phone_direct')),
        'company_phone',    coalesce(core.norm_phone(core.csv_val(d, 'company_phone')), core.csv_val(d, 'company_phone'))
    ));

    -- ---------------- warnings: values that break the spec ----------------
    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           ru.col, core.csv_val(r.d, ru.col), 'warning', ru.problem
      from _ll_rows r
     cross join (values
        ('source_type',            '^(usaspending|portal|inbound_form|event|referral|partner|legacy)$', 'not an allowed source_type'),
        ('data_source',            '^(apollo|other)$',                                   'not apollo or other'),
        ('company_phone',          '^\+1[0-9]{10}$',                                     'not a 10-digit US number'),
        ('company_state',          '^[A-Z]{2}$',                                         'not a two-letter state'),
        ('contact_state',          '^[A-Z]{2}$',                                         'not a two-letter state'),
        ('naics_code',             '^[0-9]{6}$',                                         'not 6 digits'),
        ('employee_count',         '^[0-9]+$',                                           'not a whole number'),
        ('contract_awards_12mo',   '^[0-9]+$',                                           'not a whole number'),
        ('award_value_12mo',       '^[0-9]+(\.[0-9]{1,2})?$',                            'not a plain number (no $ or commas)'),
        ('job_title_source',       '^(portal|apollo|both)$',                             'not portal, apollo or both'),
        ('seniority',              '^(owner|c_suite|vp|director|manager|individual)$',   'not an allowed seniority'),
        ('department',             '^(executive|operations|sales|business_development|proposals|other)$', 'not an allowed department'),
        ('owns_proposals',         '^(yes|no)$',                                         'not yes or no'),
        ('email',                  '^[a-z0-9._%+''-]+@[a-z0-9.-]+\.[a-z]{2,}$',          'not a valid email address'),
        ('email_type',             '^(business|generic|personal)$',                      'not business, generic or personal'),
        ('email_status',           '^(verified|catch_all|unverified)$',                  'not verified, catch_all or unverified'),
        ('phone_direct',           '^\+1[0-9]{10}$',                                     'not a 10-digit US number'),
        ('phone_type',             '^(mobile|direct|company_main|shared_office|toll_free)$', 'not an allowed phone_type'),
        ('enriched_at',            '^[0-9]{4}-[0-9]{2}-[0-9]{2}$',                       'not a YYYY-MM-DD date'),
        ('icp_score',              '^([0-9]|[1-9][0-9]|100)$',                           'not a whole number from 0 to 100'),
        ('icp_result',             '^(Qualified - Verified|Qualified - Likely|Potential ICP)$', 'not an allowed icp_result'),
        ('revenue_range',          '^(Below \$2M|\$2M-\$5M|\$5M-\$10M|\$10M-\$25M|\$25M-\$50M|\$50M-\$100M|Above \$100M)$', 'not an allowed revenue_range'),
        ('proposal_intensity',     '^(High|Medium|Low)$',                                'not High, Medium or Low'),
        ('govcon_status',          '^(Confirmed|Possible|Not Confirmed)$',               'not Confirmed, Possible or Not Confirmed'),
        ('operational_complexity', '^(High|Medium|Low)$',                                'not High, Medium or Low')
     ) ru(col, pattern, problem)
     where core.csv_val(r.d, ru.col) is not null
       and core.csv_val(r.d, ru.col) !~ ru.pattern
       and not exists (select 1 from _ll_issues i where i.row_key = r.row_key and i.column_name = ru.col);

    -- a well-formed date that isn't a real date (2026-02-31)
    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           'enriched_at', core.csv_val(r.d, 'enriched_at'), 'warning', 'not a real date'
      from _ll_rows r
     where core.csv_val(r.d, 'enriched_at') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
       and core.try_date(core.csv_val(r.d, 'enriched_at')) is null;

    -- drop every flagged value (the row still loads)
    update _ll_rows r set d = r.d - x.cols
      from (select row_key, array_agg(distinct column_name) as cols from _ll_issues group by row_key) x
     where x.row_key = r.row_key;

    -- ---------------- errors: the row can't load ----------------
    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           q.col, null, 'error', 'required value missing or invalid'
      from _ll_rows r
     cross join (values ('schema_version', false), ('lead_id', false), ('lead_source_list', false),
                        ('source_type', false), ('source_name', false), ('data_source', false),
                        ('company_id', false), ('company_name', false),
                        ('first_name', true)) q(col, person_only)
     where core.csv_val(r.d, q.col) is null
       and (not q.person_only or r.file_kind = 'main');

    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           'lead_source_list', core.csv_val(r.d, 'lead_source_list'), 'error',
           'does not match the list ID ' || p_list_id
      from _ll_rows r
     where core.csv_val(r.d, 'lead_source_list') <> p_list_id;

    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           'lead_id', core.csv_val(r.d, 'lead_id'), 'error',
           case when r.file_kind = 'accounts'
                then 'must be the list ID, a dash, A and the row number'
                else 'must be the list ID, a dash and the row number' end
      from _ll_rows r
     where core.csv_val(r.d, 'lead_id') is not null
       and left(core.csv_val(r.d, 'lead_id'),
                length(p_list_id) + case when r.file_kind = 'accounts' then 2 else 1 end)
           <> p_list_id || case when r.file_kind = 'accounts' then '-A' else '-' end;

    insert into _ll_issues
    select r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
           'email / phone_direct', null, 'error', 'no valid email or phone_direct'
      from _ll_rows r
     where r.file_kind = 'main'
       and core.csv_val(r.d, 'email') is null
       and core.csv_val(r.d, 'phone_direct') is null;

    create temp table _ll_ok as
    select r.* from _ll_rows r
     where not exists (select 1 from _ll_issues i where i.row_key = r.row_key and i.severity = 'error');

    -- ---------------- the list ----------------
    select * into v_first from _ll_ok order by (file_kind = 'main') desc, row_number limit 1;
    if found then
        insert into core.source_lists (list_id, source_type, source_name, schema_version,
                                       icp_model_version, delivered_at, owner_rep_id, owner_assigned_at)
        values (p_list_id,
                core.csv_val(v_first.d, 'source_type'),
                core.csv_val(v_first.d, 'source_name'),
                core.csv_val(v_first.d, 'schema_version'),
                core.csv_val(v_first.d, 'icp_model_version'),
                coalesce(core.try_date(left(p_list_id, 10)), current_date),
                v_owner, now())
        on conflict (list_id) do update set
            source_type       = excluded.source_type,
            source_name       = excluded.source_name,
            schema_version    = excluded.schema_version,
            icp_model_version = coalesce(excluded.icp_model_version, core.source_lists.icp_model_version),
            owner_rep_id      = coalesce(core.source_lists.owner_rep_id, excluded.owner_rep_id),
            owner_assigned_at = coalesce(core.source_lists.owner_assigned_at, excluded.owner_assigned_at);
    end if;

    -- ---------------- companies ----------------
    create temp table _ll_company_map (src_id text primary key, company_id uuid not null);

    for r in
        select distinct on (core.csv_val(d, 'company_id'))
               core.csv_val(d, 'company_id') as src_id, d
          from _ll_ok
         order by core.csv_val(d, 'company_id'), (file_kind = 'main') desc, row_number
    loop
        v_company := null;

        -- match: UEI, then the delivered company_id, then domain
        if core.csv_val(r.d, 'uei') is not null then
            select company_id into v_company from core.company_aliases
             where alias_type = 'uei' and alias_value = core.csv_val(r.d, 'uei');
            if v_company is null then
                select company_id into v_company from core.companies where uei = core.csv_val(r.d, 'uei');
            end if;
        end if;
        if v_company is null then
            select company_id into v_company from core.company_aliases
             where alias_type = 'source_company_id' and alias_value = r.src_id;
        end if;
        if v_company is null and core.csv_val(r.d, 'company_domain') is not null then
            select company_id into v_company from core.company_aliases
             where alias_type = 'domain' and alias_value = core.csv_val(r.d, 'company_domain');
        end if;

        if v_company is null then
            insert into core.companies (name, uei, domain, phone, state, naics_code, industry, first_list_id)
            values (core.csv_val(r.d, 'company_name'),
                    case when not exists (select 1 from core.companies x where x.uei = core.csv_val(r.d, 'uei'))
                         then core.csv_val(r.d, 'uei') end,
                    core.csv_val(r.d, 'company_domain'),
                    core.csv_val(r.d, 'company_phone'),
                    core.csv_val(r.d, 'company_state'),
                    core.csv_val(r.d, 'naics_code'),
                    core.csv_val(r.d, 'industry'),
                    p_list_id)
            returning company_id into v_company;
            v_new_co := v_new_co + 1;
        else
            -- fill gaps only; never overwrite what's already known
            update core.companies c set
                uei        = coalesce(c.uei, case when not exists (select 1 from core.companies x
                                                                     where x.uei = core.csv_val(r.d, 'uei'))
                                                  then core.csv_val(r.d, 'uei') end),
                domain     = coalesce(c.domain,     core.csv_val(r.d, 'company_domain')),
                phone      = coalesce(c.phone,      core.csv_val(r.d, 'company_phone')),
                state      = coalesce(c.state,      core.csv_val(r.d, 'company_state')),
                naics_code = coalesce(c.naics_code, core.csv_val(r.d, 'naics_code')),
                industry   = coalesce(c.industry,   core.csv_val(r.d, 'industry')),
                updated_at = now()
             where c.company_id = v_company;
            v_match_co := v_match_co + 1;
        end if;

        insert into core.company_aliases (alias_type, alias_value, company_id)
        values ('source_company_id', r.src_id, v_company) on conflict do nothing;
        if core.csv_val(r.d, 'uei') is not null then
            insert into core.company_aliases (alias_type, alias_value, company_id)
            values ('uei', core.csv_val(r.d, 'uei'), v_company) on conflict do nothing;
        end if;
        if core.csv_val(r.d, 'company_domain') is not null then
            insert into core.company_aliases (alias_type, alias_value, company_id)
            values ('domain', core.csv_val(r.d, 'company_domain'), v_company) on conflict do nothing;
        end if;

        insert into _ll_company_map values (r.src_id, v_company);

        -- facts as of this list
        insert into core.company_snapshots (company_id, list_id, employee_count, contract_awards_12mo,
                                            award_value_12mo, primary_agency)
        values (v_company, p_list_id,
                core.csv_val(r.d, 'employee_count')::int,
                core.csv_val(r.d, 'contract_awards_12mo')::int,
                core.csv_val(r.d, 'award_value_12mo')::numeric,
                core.csv_val(r.d, 'primary_agency'))
        on conflict (company_id, list_id) do update set
            employee_count       = excluded.employee_count,
            contract_awards_12mo = excluded.contract_awards_12mo,
            award_value_12mo     = excluded.award_value_12mo,
            primary_agency       = excluded.primary_agency;

        -- what the ICP model said
        if core.csv_val(r.d, 'icp_model_version') is not null then
            insert into core.icp_scores (company_id, list_id, model_version, icp_score, icp_result,
                                         revenue_range, proposal_intensity, govcon_status, operational_complexity)
            values (v_company, p_list_id, core.csv_val(r.d, 'icp_model_version'),
                    core.csv_val(r.d, 'icp_score')::smallint,
                    core.csv_val(r.d, 'icp_result'),
                    core.csv_val(r.d, 'revenue_range'),
                    core.csv_val(r.d, 'proposal_intensity'),
                    core.csv_val(r.d, 'govcon_status'),
                    core.csv_val(r.d, 'operational_complexity'))
            on conflict (company_id, list_id, model_version) do update set
                icp_score              = excluded.icp_score,
                icp_result             = excluded.icp_result,
                revenue_range          = excluded.revenue_range,
                proposal_intensity     = excluded.proposal_intensity,
                govcon_status          = excluded.govcon_status,
                operational_complexity = excluded.operational_complexity;
        end if;
    end loop;

    -- ---------------- people (main file rows) ----------------
    create temp table _ll_new (lead_id text primary key);

    for r in select * from _ll_ok where file_kind = 'main' order by row_number loop
        select company_id into v_company from _ll_company_map
         where src_id = core.csv_val(r.d, 'company_id');
        v_contact := null;

        -- match: Apollo ID, then email, then LinkedIn, then same name at the same company
        if core.csv_val(r.d, 'apollo_person_id') is not null then
            select contact_id into v_contact from core.contact_identities
             where id_type = 'apollo_person_id' and id_value = core.csv_val(r.d, 'apollo_person_id');
        end if;
        if v_contact is null and core.csv_val(r.d, 'email') is not null then
            select contact_id into v_contact from core.contact_identities
             where id_type = 'email' and id_value = core.csv_val(r.d, 'email');
        end if;
        if v_contact is null and core.csv_val(r.d, 'linkedin_url') is not null then
            select contact_id into v_contact from core.contact_identities
             where id_type = 'linkedin_url'
               and id_value = rtrim(lower(core.csv_val(r.d, 'linkedin_url')), '/');
        end if;
        if v_contact is null then
            select contact_id into v_contact from core.contacts
             where company_id = v_company
               and lower(first_name) = lower(core.csv_val(r.d, 'first_name'))
               and lower(last_name) is not distinct from lower(core.csv_val(r.d, 'last_name'))
             limit 1;
        end if;

        -- the same person twice in this list: keep the first, reject the rest
        if v_contact is not null then
            select lead_id into v_dup_lead from core.list_leads
             where list_id = p_list_id and contact_id = v_contact
               and lead_id <> core.csv_val(r.d, 'lead_id')
             limit 1;
            if v_dup_lead is not null then
                insert into _ll_issues values (r.row_key, r.file_name, r.row_number, core.csv_val(r.d, 'lead_id'),
                                               'lead_id', core.csv_val(r.d, 'lead_id'), 'error',
                                               'same person as ' || v_dup_lead || ' in this list');
                v_dup_lead := null;
                continue;
            end if;
        end if;

        if v_contact is null then
            insert into core.contacts (company_id, first_name, last_name, job_title, job_title_source,
                                       seniority, department, linkedin_url, owns_proposals,
                                       state, time_zone, first_list_id)
            values (v_company,
                    core.csv_val(r.d, 'first_name'),
                    core.csv_val(r.d, 'last_name'),
                    core.csv_val(r.d, 'job_title'),
                    core.csv_val(r.d, 'job_title_source'),
                    core.csv_val(r.d, 'seniority'),
                    core.csv_val(r.d, 'department'),
                    core.csv_val(r.d, 'linkedin_url'),
                    case core.csv_val(r.d, 'owns_proposals') when 'yes' then true when 'no' then false end,
                    core.csv_val(r.d, 'contact_state'),
                    core.csv_val(r.d, 'time_zone'),
                    p_list_id)
            returning contact_id into v_contact;
            v_new_ct := v_new_ct + 1;
        else
            -- newer title info wins when present
            update core.contacts c set
                company_id       = v_company,
                job_title        = coalesce(core.csv_val(r.d, 'job_title'),        c.job_title),
                job_title_source = coalesce(core.csv_val(r.d, 'job_title_source'), c.job_title_source),
                seniority        = coalesce(core.csv_val(r.d, 'seniority'),        c.seniority),
                department       = coalesce(core.csv_val(r.d, 'department'),       c.department),
                linkedin_url     = coalesce(c.linkedin_url, core.csv_val(r.d, 'linkedin_url')),
                owns_proposals   = coalesce(case core.csv_val(r.d, 'owns_proposals')
                                                when 'yes' then true when 'no' then false end,
                                            c.owns_proposals),
                last_name        = coalesce(c.last_name, core.csv_val(r.d, 'last_name')),
                state            = coalesce(core.csv_val(r.d, 'contact_state'), c.state),
                time_zone        = coalesce(core.csv_val(r.d, 'time_zone'),     c.time_zone),
                updated_at       = now()
             where c.contact_id = v_contact;
            v_match_ct := v_match_ct + 1;
        end if;

        -- identities
        if core.csv_val(r.d, 'apollo_person_id') is not null then
            insert into core.contact_identities (id_type, id_value, contact_id)
            values ('apollo_person_id', core.csv_val(r.d, 'apollo_person_id'), v_contact) on conflict do nothing;
        end if;
        if core.csv_val(r.d, 'email') is not null then
            insert into core.contact_identities (id_type, id_value, contact_id)
            values ('email', core.csv_val(r.d, 'email'), v_contact) on conflict do nothing;
        end if;
        if core.csv_val(r.d, 'linkedin_url') is not null then
            insert into core.contact_identities (id_type, id_value, contact_id)
            values ('linkedin_url', rtrim(lower(core.csv_val(r.d, 'linkedin_url')), '/'), v_contact)
            on conflict do nothing;
        end if;

        -- email and phones
        if core.csv_val(r.d, 'email') is not null then
            insert into core.contact_points as cp (contact_id, kind, value, subtype, email_status,
                                                   is_primary, enriched_at, source_list_id)
            values (v_contact, 'email', core.csv_val(r.d, 'email'),
                    core.csv_val(r.d, 'email_type'), core.csv_val(r.d, 'email_status'),
                    not exists (select 1 from core.contact_points x
                                 where x.contact_id = v_contact and x.kind = 'email' and x.is_primary),
                    core.try_date(core.csv_val(r.d, 'enriched_at')), p_list_id)
            on conflict (contact_id, kind, value) do update set
                subtype      = coalesce(excluded.subtype, cp.subtype),
                email_status = coalesce(excluded.email_status, cp.email_status),
                enriched_at  = greatest(cp.enriched_at, excluded.enriched_at);
        end if;
        if core.csv_val(r.d, 'phone_direct') is not null then
            insert into core.contact_points as cp (contact_id, kind, value, subtype,
                                                   is_primary, enriched_at, source_list_id)
            values (v_contact, 'phone', core.csv_val(r.d, 'phone_direct'), core.csv_val(r.d, 'phone_type'),
                    not exists (select 1 from core.contact_points x
                                 where x.contact_id = v_contact and x.kind = 'phone' and x.is_primary),
                    core.try_date(core.csv_val(r.d, 'enriched_at')), p_list_id)
            on conflict (contact_id, kind, value) do update set
                subtype     = coalesce(excluded.subtype, cp.subtype),
                enriched_at = greatest(cp.enriched_at, excluded.enriched_at);
        end if;
        -- every additional number; the first becomes primary only if there's no phone_direct
        insert into core.contact_points as cp (contact_id, kind, value, subtype,
                                               is_primary, enriched_at, source_list_id)
        select v_contact, 'phone', ep.phone, ep.typ,
               ep.rn = 1 and not exists (select 1 from core.contact_points x
                                          where x.contact_id = v_contact and x.kind = 'phone' and x.is_primary),
               core.try_date(core.csv_val(r.d, 'enriched_at')), p_list_id
          from (select q.phone, q.typ, row_number() over (order by q.ord) as rn
                  from (select distinct on (e.x ->> 'phone')
                               e.x ->> 'phone' as phone, e.x ->> 'type' as typ, e.ord
                          from jsonb_array_elements(coalesce(r.d -> '_extra_phones', '[]'::jsonb))
                               with ordinality as e(x, ord)
                         order by e.x ->> 'phone', e.ord) q) ep
        on conflict (contact_id, kind, value) do update set
            subtype     = coalesce(excluded.subtype, cp.subtype),
            enriched_at = greatest(cp.enriched_at, excluded.enriched_at);

        -- the lead itself
        insert into core.list_leads (lead_id, list_id, row_number, company_id, contact_id, data_source)
        values (core.csv_val(r.d, 'lead_id'), p_list_id, r.row_number, v_company, v_contact,
                core.csv_val(r.d, 'data_source'))
        on conflict (lead_id) do update set
            row_number  = excluded.row_number,
            company_id  = excluded.company_id,
            contact_id  = excluded.contact_id,
            data_source = excluded.data_source
        returning (xmax = 0) into v_is_new;
        if v_is_new then
            insert into _ll_new values (core.csv_val(r.d, 'lead_id'));
        end if;
    end loop;

    -- ---------------- account-only rows ----------------
    with ins as (
        insert into core.list_leads (lead_id, list_id, row_number, company_id, contact_id, data_source)
        select core.csv_val(o.d, 'lead_id'), p_list_id, o.row_number, m.company_id, null,
               core.csv_val(o.d, 'data_source')
          from _ll_ok o
          join _ll_company_map m on m.src_id = core.csv_val(o.d, 'company_id')
         where o.file_kind = 'accounts'
        on conflict (lead_id) do update set
            row_number  = excluded.row_number,
            company_id  = excluded.company_id,
            data_source = excluded.data_source
        returning lead_id, (xmax = 0) as is_new
    )
    insert into _ll_new select lead_id from ins where is_new;

    -- ---------------- suppression (new leads only) ----------------
    update core.list_leads ll set suppressed_reason = s.reason
      from (
        select n.lead_id,
            case
              when exists (
                  select 1 from core.suppressions sp
                   where (sp.expires_at is null or sp.expires_at > now())
                     and (   (sp.kind = 'company' and sp.value = l.company_id::text)
                          or (sp.kind = 'contact' and sp.value = l.contact_id::text)
                          or (sp.kind = 'domain'  and sp.value = co.domain)
                          or (sp.kind in ('email','phone') and exists (
                                select 1 from core.contact_points cp
                                 where cp.contact_id = l.contact_id
                                   and cp.kind = sp.kind and cp.value = sp.value))))
                then 'do_not_contact'
              when exists (
                  select 1 from core.deals d
                    join core.stage_events se on se.deal_id = d.deal_id
                   where d.company_id = l.company_id and se.stage = 'closed_won'
                     and (d.first_lead_id is null
                          or d.first_lead_id not in (select lead_id from core.list_leads where list_id = p_list_id)))
                then 'customer'
              when exists (
                  select 1 from core.deals d
                   where d.company_id = l.company_id and d.closed_at is null
                     and not exists (select 1 from core.stage_events se
                                      where se.deal_id = d.deal_id and se.stage in ('closed_won','closed_lost'))
                     and (d.first_lead_id is null
                          or d.first_lead_id not in (select lead_id from core.list_leads where list_id = p_list_id)))
                then 'open_deal'
              when p_company_exclusive and exists (
                  select 1 from core.lead_assignments la
                    join core.list_leads x on x.lead_id = la.lead_id
                   where x.company_id = l.company_id
                     and x.list_id <> p_list_id
                     and la.unassigned_at is null
                     and la.rep_id <> v_owner)
                then 'owned_by_other_rep'
              when l.contact_id is not null and exists (
                  select 1 from core.touches t
                   where t.contact_id = l.contact_id
                     and t.occurred_at > now() - make_interval(days => p_recent_days)
                     and (t.lead_id is null
                          or t.lead_id not in (select lead_id from core.list_leads where list_id = p_list_id)))
                then 'recently_contacted'
            end as reason
          from _ll_new n
          join core.list_leads l  on l.lead_id = n.lead_id
          join core.companies  co on co.company_id = l.company_id
      ) s
     where ll.lead_id = s.lead_id and s.reason is not null;

    -- ---------------- assign everything clean to the list's owner ----------------
    insert into core.lead_assignments (lead_id, rep_id, assigned_at, reason)
    select ll.lead_id, v_owner, now(), 'initial'
      from core.list_leads ll
     where ll.list_id = p_list_id
       and ll.suppressed_reason is null
       and not exists (select 1 from core.lead_assignments la
                        where la.lead_id = ll.lead_id and la.unassigned_at is null);

    -- ---------------- signals file ----------------
    insert into _ll_issues
    select null, sr.file_name, sr.row_number, null, 'company_id', core.csv_val(sr.row_data, 'company_id'),
           'error', 'company_id not found in this list'
      from raw.signal_rows sr
      join raw.deliveries dv on dv.file_name = sr.file_name
     where dv.list_id = p_list_id
       and not exists (select 1 from _ll_company_map m where m.src_id = core.csv_val(sr.row_data, 'company_id'));

    insert into _ll_issues
    select null, sr.file_name, sr.row_number, null, 'signal_name / as_of', null,
           'error', 'signal_name missing or as_of not a YYYY-MM-DD date'
      from raw.signal_rows sr
      join raw.deliveries dv on dv.file_name = sr.file_name
     where dv.list_id = p_list_id
       and (core.csv_val(sr.row_data, 'signal_name') is null
            or core.try_date(core.csv_val(sr.row_data, 'as_of')) is null);

    insert into core.company_signals (company_id, signal_name, value, as_of, source, list_id)
    select distinct on (m.company_id, sig.signal_name, sig.as_of, sig.source)
           m.company_id, sig.signal_name, sig.value, sig.as_of, sig.source, p_list_id
      from (select core.csv_val(sr.row_data, 'company_id')            as src_id,
                   core.csv_val(sr.row_data, 'signal_name')           as signal_name,
                   core.csv_val(sr.row_data, 'value')                 as value,
                   core.try_date(core.csv_val(sr.row_data, 'as_of'))  as as_of,
                   coalesce(core.csv_val(sr.row_data, 'source'), 'unknown') as source,
                   dv.version, sr.row_number
              from raw.signal_rows sr
              join raw.deliveries dv on dv.file_name = sr.file_name
             where dv.list_id = p_list_id) sig
      join _ll_company_map m on m.src_id = sig.src_id
     where sig.signal_name is not null and sig.as_of is not null
     order by m.company_id, sig.signal_name, sig.as_of, sig.source, sig.version desc, sig.row_number desc
    on conflict (company_id, signal_name, as_of, source) do update set value = excluded.value;

    -- ---------------- record problems and file status ----------------
    insert into raw.load_errors (file_name, row_number, lead_id, column_name, value, severity, problem)
    select file_name, row_number, lead_id, column_name, value, severity, problem from _ll_issues;

    update raw.deliveries dv set
        error_count   = (select count(distinct e.row_number) from raw.load_errors e
                          where e.file_name = dv.file_name and e.severity = 'error'),
        warning_count = (select count(*) from raw.load_errors e
                          where e.file_name = dv.file_name and e.severity = 'warning'),
        loaded_at     = now()
     where dv.list_id = p_list_id;

    update raw.deliveries dv set
        status = case when dv.error_count = 0 then 'loaded'
                      when dv.error_count >= coalesce(dv.row_count, 0) then 'rejected'
                      else 'partially_loaded' end
     where dv.list_id = p_list_id;

    update core.source_lists sl set
        row_count          = (select count(*) from core.list_leads where list_id = p_list_id and contact_id is not null),
        accounts_row_count = (select count(*) from core.list_leads where list_id = p_list_id and contact_id is null)
     where sl.list_id = p_list_id;

    -- ---------------- summary ----------------
    return query
    select 'rows in files (latest version)'::text,          count(*)::bigint from _ll_rows
    union all
    select 'rows rejected (see raw.load_errors)',             count(distinct coalesce(row_key, file_name || '#' || row_number))::bigint
      from _ll_issues where severity = 'error'
    union all
    select 'values dropped (warnings)',                       count(*)::bigint from _ll_issues where severity = 'warning'
    union all
    select '  new companies',                                v_new_co::bigint
    union all
    select '  matched existing companies',                    v_match_co::bigint
    union all
    select '  new people',                                    v_new_ct::bigint
    union all
    select '  matched existing people',                       v_match_ct::bigint
    union all
    select 'leads added this run',                            count(*)::bigint from _ll_new
    union all
    select 'leads in list (total)',                           count(*)::bigint from core.list_leads where list_id = p_list_id
    union all
    select '  suppressed: ' || suppressed_reason,             count(*)::bigint
      from core.list_leads where list_id = p_list_id and suppressed_reason is not null
     group by suppressed_reason
    union all
    select '  assigned to ' || (select full_name from core.reps where rep_id = v_owner),
           count(*)::bigint
      from core.lead_assignments la
      join core.list_leads ll on ll.lead_id = la.lead_id
     where ll.list_id = p_list_id and la.unassigned_at is null and la.rep_id = v_owner;
end $$;


-- ---------------------------------------------------------------------
-- List-level checks only. Should always be empty.
-- ---------------------------------------------------------------------
create or replace view analytics.ownership_conflicts as
select
    case when sl.owner_rep_id is null then 'list has no owner'
         else 'lead not with list owner' end as conflict,
    ll.list_id,
    ll.company_id,
    co.name                                  as company_name,
    string_agg(distinct r.full_name, ', ')   as reps
from core.lead_assignments la
join core.list_leads   ll on ll.lead_id = la.lead_id
join core.source_lists sl on sl.list_id = ll.list_id
join core.companies    co on co.company_id = ll.company_id
join core.reps         r  on r.rep_id = la.rep_id
where la.unassigned_at is null
  and la.rep_id is distinct from sl.owner_rep_id
group by ll.list_id, ll.company_id, co.name, sl.owner_rep_id;

-- ---------------------------------------------------------------------
-- The HubSpot import file. Export it filtered to one list and upload as is:
--   select * from analytics.hubspot_import_file where "LP List ID" = '<list_id>';
-- Column names match HubSpot labels so they map automatically; time zones are in
-- HubSpot's format; Lead Status is New so contacts land in the SDR's dial segment.
-- Contacts already in HubSpot (hubspot_contact_id known) are left out.
-- ---------------------------------------------------------------------
create or replace view analytics.hubspot_import_file as
select
    q.email                                                           as "Email",
    q.first_name                                                      as "First Name",
    q.last_name                                                       as "Last Name",
    q.job_title                                                       as "Job Title",
    q.phone                                                           as "Phone Number",
    q.company_name                                                    as "Company Name",
    q.contact_state                                                   as "State/Region",
    replace(replace(lower(q.time_zone), '/', '_slash_'), '-', '_hyphen_') as "Time Zone",
    q.owner_email                                                     as "Contact owner",
    'New'::text                                                       as "Lead Status",
    q.lp_lead_id                                                      as "LP Lead ID",
    q.lp_list_id                                                      as "LP List ID",
    q.lp_company_id::text                                             as "LP Company ID",
    q.lp_list_id                                                      as "Lead Source List"
from analytics.hubspot_import_queue q
where q.hubspot_contact_id is null;
