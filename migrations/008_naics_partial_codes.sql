-- 008: accept NAICS codes of 2 to 6 digits.
-- USAspending leads always carry a full 6-digit code. On portal leads the code comes
-- from Apollo, which sometimes returns a less detailed one (5, 4 or 3 digits). Those
-- are real NAICS codes at a higher level of the hierarchy, so keep them as delivered:
-- don't drop them and don't pad them with zeros.
-- Rerunnable.

-- 1. core.companies: char(6) would pad a 5-digit code with a trailing space, so switch to varchar(6).
alter table core.companies drop constraint if exists companies_naics_code_check;
alter table core.companies alter column naics_code type varchar(6) using btrim(naics_code);
alter table core.companies add constraint companies_naics_code_check
    check (naics_code ~ '^[0-9]{2,6}$');

-- 2. core.load_list: relax the naics_code validation rule (it was 6 digits only).
do $mig$
declare
    v_def text;
    v_new text;
begin
    select pg_get_functiondef('core.load_list(text,text,integer,boolean)'::regprocedure) into v_def;
    v_new := replace(v_def, $q$'^[0-9]{6}$',$q$, $q$'^[0-9]{2,6}$',$q$);
    v_new := replace(v_new, $q$'not 6 digits'$q$, $q$'not a 2- to 6-digit NAICS code'$q$);
    if v_new = v_def then
        if position('^[0-9]{2,6}$' in v_def) > 0 then
            return;  -- already applied
        end if;
        raise exception 'NAICS rule not found in core.load_list; nothing changed';
    end if;
    execute v_new;
end
$mig$;
