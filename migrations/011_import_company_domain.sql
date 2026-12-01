-- 011: the HubSpot import file carries the company's domain.
-- Imported as one file with two objects (Contacts + Companies), HubSpot matches or creates
-- each company by domain and associates the contact with it, with or without a contact email.
-- New column is appended at the end, so create or replace keeps every existing column. Rerunnable.

create or replace view analytics.hubspot_import_file as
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
    q.lp_list_id                                                    as "Lead Source List",
    q.company_domain                                                as "Company Domain Name"
from analytics.hubspot_import_queue q
where q.hubspot_contact_id is null;

comment on view analytics.hubspot_import_file is
  'HubSpot import file: one row per workable person not yet in HubSpot, with HubSpot column labels. Never sets Lead Status (009). Company Domain Name lets a Contacts + Companies import associate each contact with its company (011).';
