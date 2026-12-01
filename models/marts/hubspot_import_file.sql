-- The HubSpot import file. Export filtered to one list and upload as is:
--   select * from analytics.hubspot_import_file where "LP List ID" = '<list_id>';
-- Column names match HubSpot labels; time zones are in HubSpot's format;
-- Never sets Lead Status: it belongs to whoever works the lead (New until the SDR
-- dials them in Nooks). New contacts arrive with no status; the SDR's dial segment
-- includes "Lead Status is unknown".
-- Company Domain Name lets a Contacts + Companies import link each contact to its company.
select
    q.email                                                               as "Email",
    q.first_name                                                          as "First Name",
    q.last_name                                                           as "Last Name",
    q.job_title                                                           as "Job Title",
    q.phone                                                               as "Phone Number",
    q.company_name                                                        as "Company Name",
    q.contact_state                                                       as "State/Region",
    replace(replace(lower(q.time_zone), '/', '_slash_'), '-', '_hyphen_') as "Time Zone",
    q.owner_email                                                         as "Contact owner",
    q.lp_lead_id                                                          as "LP Lead ID",
    q.lp_list_id                                                          as "LP List ID",
    q.lp_company_id::text                                                 as "LP Company ID",
    q.lp_list_id                                                          as "Lead Source List",
    q.company_domain                                                      as "Company Domain Name"
from {{ ref('hubspot_import_queue') }} q
where q.hubspot_contact_id is null
