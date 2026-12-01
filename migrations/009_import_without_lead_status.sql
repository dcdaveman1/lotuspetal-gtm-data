-- 009: the HubSpot import file no longer sets Lead Status.
-- Lead Status belongs to whoever works the lead: it moves from New to worked once the
-- SDR dials the person in Nooks. An import must only add facts (who the person is, which
-- list they came from, who owns them). Sending 'New' reset contacts already in HubSpot,
-- including ones already dialed, back to New.
-- New contacts now arrive with no Lead Status; the SDR's active dial segment includes
-- "Lead Status is unknown" so they still show up.
-- Rerunnable. A column can't be dropped with create or replace view, so drop and recreate.

drop view if exists analytics.hubspot_import_file;

create view analytics.hubspot_import_file as
select
    q.email                                                         as "Email",
    q.first_name                                                    as "First Name",
    q.last_name                                                     as "Last Name",
    q.job_title                                                     as "Job Title",
    q.phone                                                         as "Phone Number",
    q.company_name                                                  as "Company Name",
    q.contact_state                                                 as "State/Region",
    replace(replace(lower(q.time_zone), '/', '_slash_'), '-', '_hyphen_') as "Time Zone",
    q.owner_email                                                   as "Contact owner",
    q.lp_lead_id                                                    as "LP Lead ID",
    q.lp_list_id                                                    as "LP List ID",
    q.lp_company_id::text                                           as "LP Company ID",
    q.lp_list_id                                                    as "Lead Source List"
from analytics.hubspot_import_queue q
where q.hubspot_contact_id is null;

comment on view analytics.hubspot_import_file is
  'HubSpot import file: one row per workable person not yet in HubSpot, with HubSpot column labels. Never sets Lead Status (009).';
