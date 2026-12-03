-- 027: raw.ingest_file(file_name, rows): ingest a whole delivery file in one call, without the stage.
--
-- Step 1 of automated ingestion. The list-ingest Edge Function reads each new CSV from the OneDrive
-- folder, parses it, and calls raw.ingest_file once per file with the rows as a JSON array, so any
-- number of files can arrive together. raw.csv_stage / raw.signal_stage stay for manual loads in DBeaver
-- (one file at a time), and raw.ingest_staged_file now hands the stage to raw.ingest_file, so both paths
-- apply the same rules.
--
-- Rules (both paths):
--   - The file name is the list ID, plus an optional _accounts or _signals and an optional _vN, plus
--     .csv: 2026-12-04_usaspending_list13.csv, 2026-12-04_usaspending_list13_v2.csv, ...
--   - The list ID must start with a real date and contain only letters, digits, - and _:
--     YYYY-MM-DD_<label>. One file per list; no _calling / _sequence split is needed.
--   - New: a list can't receive the same kind and version twice, even under a slightly different
--     name (X and X.csv used to be accepted as two files). A correction is sent as _v2, _v3, ...
--   - Headers are matched case-insensitively, with spaces as underscores. Columns the database doesn't
--     know are kept in raw but listed in the delivery's notes so the list team can see the typo.
--   - Identical content to an earlier file is accepted with a warning, as before.
--
-- Returns jsonb: {file_name, list_id, kind, version, rows, unknown_columns, same_content_as}.

create or replace function raw.ingest_file(p_file_name text, p_rows jsonb)
returns jsonb
language plpgsql
set search_path = raw, core, public
as $fn$
declare
    v_name    text := btrim(p_file_name);
    v_base    text;
    v_kind    text;
    v_version int := 1;
    v_list    text;
    v_allowed text[];
    v_rows    jsonb;
    v_n       int;
    v_hash    text;
    v_dupe    text;
    v_unknown text[];
    v_clash   text;
begin
    if v_name is null or v_name = '' then
        raise exception 'A file name is required.';
    end if;
    if p_rows is null or jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
        raise exception 'File % has no rows.', v_name;
    end if;
    if exists (select 1 from jsonb_array_elements(p_rows) e where jsonb_typeof(e) <> 'object') then
        raise exception 'File %: every row must be a JSON object of column -> value.', v_name;
    end if;
    if exists (select 1 from raw.deliveries where file_name = v_name) then
        raise exception 'File % was already ingested. A corrected file needs a new name (add _v2).', v_name;
    end if;

    -- name -> list ID, kind, version (same parsing as before 027)
    v_base := regexp_replace(v_name, '\.csv$', '', 'i');
    if v_base ~ '_v[0-9]+$' then
        v_version := substring(v_base from '_v([0-9]+)$')::int;
        v_base := regexp_replace(v_base, '_v[0-9]+$', '');
    end if;
    v_kind := case when v_base ~ '_accounts$' then 'accounts'
                   when v_base ~ '_signals$'  then 'signals'
                   else 'main' end;
    v_list := regexp_replace(v_base, '_(accounts|signals)$', '');
    if v_list ~ '_v[0-9]+$' then
        v_version := substring(v_list from '_v([0-9]+)$')::int;
        v_list := regexp_replace(v_list, '_v[0-9]+$', '');
    end if;

    if v_list !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[A-Za-z0-9_-]+$' or core.try_date(left(v_list, 10)) is null then
        raise exception 'File %: the name must start with the list ID, YYYY-MM-DD_<label> (letters, digits, - and _), e.g. 2026-12-04_usaspending_list13.csv', v_name;
    end if;

    select file_name into v_clash from raw.deliveries
     where list_id = v_list and file_kind = v_kind and version = v_version limit 1;
    if v_clash is not null then
        raise exception 'List % already has a % file, version % (%). Send a correction as %_v%.csv',
            v_list, v_kind, v_version, v_clash,
            v_list || case when v_kind = 'main' then '' else '_' || v_kind end,
            (select coalesce(max(version), 1) + 1 from raw.deliveries where list_id = v_list and file_kind = v_kind);
    end if;

    -- normalise headers; note the ones the stage table doesn't have
    select array_agg(column_name::text) into v_allowed
      from information_schema.columns
     where table_schema = 'raw'
       and table_name = case when v_kind = 'signals' then 'signal_stage' else 'csv_stage' end
       and column_name <> 'stage_row';

    select jsonb_agg(r.obj order by r.ord)
      into v_rows
      from (select e.ord,
                   coalesce((select jsonb_object_agg(regexp_replace(lower(btrim(k.key)), '\s+', '_', 'g'), k.value)
                               from jsonb_each(e.obj) k), '{}'::jsonb) as obj
              from jsonb_array_elements(p_rows) with ordinality e(obj, ord)) r;

    select array_agg(distinct k order by k) into v_unknown
      from jsonb_array_elements(v_rows) r(obj), jsonb_object_keys(r.obj) k
     where k <> all (v_allowed);

    v_n := jsonb_array_length(v_rows);
    select md5(string_agg(r.obj::text, '|' order by r.ord)) into v_hash
      from jsonb_array_elements(v_rows) with ordinality r(obj, ord);
    select file_name into v_dupe from raw.deliveries where content_hash = v_hash limit 1;

    insert into raw.deliveries (file_name, list_id, file_kind, version, row_count, content_hash, notes)
    values (v_name, v_list, v_kind, v_version, v_n, v_hash,
            nullif(concat_ws('; ',
                case when v_dupe is not null then 'same content as ' || v_dupe end,
                case when v_unknown is not null then 'unknown columns kept but not loaded: ' || array_to_string(v_unknown, ', ') end),
                ''));

    if v_kind = 'signals' then
        insert into raw.signal_rows (file_name, row_number, row_data, list_id)
        select v_name, r.ord, r.obj, v_list from jsonb_array_elements(v_rows) with ordinality r(obj, ord);
    else
        insert into raw.lead_rows (list_id, file_name, row_number, row_data)
        select v_list, v_name, r.ord, r.obj from jsonb_array_elements(v_rows) with ordinality r(obj, ord);
    end if;

    return jsonb_build_object('file_name', v_name, 'list_id', v_list, 'kind', v_kind, 'version', v_version,
                              'rows', v_n, 'unknown_columns', to_jsonb(v_unknown), 'same_content_as', v_dupe);
end
$fn$;

comment on function raw.ingest_file(text, jsonb) is
    'Ingest one delivery file given as a JSON array of row objects (027). Used by the list-ingest Edge Function; raw.ingest_staged_file wraps it for manual loads.';

-- The manual path: same rules, rows taken from the stage.
create or replace function raw.ingest_staged_file(p_file_name text)
returns text
language plpgsql
set search_path = raw, core, public
as $fn$
declare
    v_signals boolean := regexp_replace(btrim(p_file_name), '(_v[0-9]+)?(\.csv)?$', '', 'i') ~ '_signals$';
    v_rows    jsonb;
    r         jsonb;
begin
    if v_signals then
        select jsonb_agg(to_jsonb(s) - 'stage_row' order by s.stage_row) into v_rows from raw.signal_stage s;
        if v_rows is null then raise exception 'raw.signal_stage is empty. Import the signals CSV into it first.'; end if;
    else
        select jsonb_agg(to_jsonb(s) - 'stage_row' order by s.stage_row) into v_rows from raw.csv_stage s;
        if v_rows is null then raise exception 'raw.csv_stage is empty. Import the CSV into it first.'; end if;
    end if;

    r := raw.ingest_file(p_file_name, v_rows);

    if v_signals then truncate raw.signal_stage restart identity;
    else truncate raw.csv_stage restart identity;
    end if;

    return format('%s: %s rows ingested as the %s file (version %s) of list %s%s',
                  r->>'file_name', r->>'rows', r->>'kind', r->>'version', r->>'list_id',
                  case when r->>'same_content_as' is not null then '. WARNING: same content as ' || (r->>'same_content_as') else '' end);
end
$fn$;

-- Only the database owner and the Edge Function (which connects as postgres) call these.
revoke execute on function raw.ingest_file(text, jsonb) from public, anon, authenticated;
revoke execute on function raw.ingest_staged_file(text) from public, anon, authenticated;
