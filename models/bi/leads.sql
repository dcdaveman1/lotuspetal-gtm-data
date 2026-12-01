-- bi.leads: team-facing view for Metabase (021). Read by bi_reader; no phones or emails.
select lf.lead_id,
       lf.list_id,
       sl.source_name                                        as list_name,
       r.full_name                                           as sdr,
       co.name                                               as company,
       concat_ws(' ', c.first_name, c.last_name)             as contact,
       c.job_title,
       coalesce(c.state, co.state)                           as state,
       lf.dials,
       lf.first_touch_at                                     as first_dial_at,
       lf.connected,
       lf.meeting_booked,
       lf.meeting_held,
       lf.reached_prospect,
       lf.wrong_number,
       (u.lead_id is not null)                               as unresponsive,
       case when lf.meeting_booked          then 'Meeting booked'
            when lf.reached_prospect        then 'Reached'
            when lf.wrong_number            then 'Wrong number'
            when u.lead_id is not null      then 'Unresponsive'
            when coalesce(lf.dials, 0) > 0  then 'Attempting'
            else 'Not dialed' end                            as stage,
       hs.properties ->> 'hs_lead_status'                    as hubspot_lead_status,
       'https://app.hubspot.com/contacts/246585940/record/0-1/' || c.hubspot_contact_id as hubspot_url
  from {{ ref('lead_funnel') }} lf
  left join {{ source('core', 'source_lists') }} sl on sl.list_id = lf.list_id
  left join {{ source('core', 'reps') }} r          on r.rep_id = sl.owner_rep_id
  left join {{ source('core', 'contacts') }} c      on c.contact_id = lf.contact_id
  left join {{ source('core', 'companies') }} co    on co.company_id = lf.company_id
  left join {{ ref('unresponsive_leads') }} u on u.lead_id = lf.lead_id
  left join {{ source('raw', 'hubspot_records') }} hs on hs.object_type = 'contacts' and hs.hubspot_id = c.hubspot_contact_id
