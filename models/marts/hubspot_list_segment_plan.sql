-- What the next hubspot-sync run does to each list's static HubSpot segment (028). Read by name by the
-- Edge Function; one row per list that needs something.
--
-- A list's workable contacts use the master segment's rule: owner = the list's SDR, LP List ID = this list,
-- Lead Status New / Attempted to Contact / blank. A status the same run is about to write (the write-back
-- plan) or has just written (core.hubspot_writes, newer than the last pull) counts already, so a lead that
-- was just reached leaves the list segment in the same run.
--
-- action:
--   create  no live segment yet, and the list has workable contacts in HubSpot
--   sync    live segment: set its members to member_ids (and rename it if the owner changed)
--   delete  live segment, the list's contacts are in HubSpot, and none is workable any more
with lists as (
    select sl.list_id, sl.owner_rep_id, r.full_name as owner_name, ri.external_id as owner_hs_id,
           r.full_name || ' · ' || sl.list_id as segment_name
      from {{ source('core', 'source_lists') }} sl
      join {{ source('core', 'reps') }} r on r.rep_id = sl.owner_rep_id
      left join {{ source('core', 'rep_identities') }} ri on ri.rep_id = r.rep_id and ri.system = 'hubspot_owner'
),
pending as (
    select hubspot_id, details ->> 'to' as to_status
      from {{ ref('hubspot_writeback_plan') }}
     where action = 'set_lead_status'
),
-- Lead Status writes that already went out but aren't in raw yet (the segment step runs after the writes,
-- when they've left the plan; the next pull brings them back from HubSpot)
written as (
    select distinct on (w.hubspot_id) w.hubspot_id, w.details ->> 'to' as to_status, w.created_at
      from {{ source('core', 'hubspot_writes') }} w
     where w.action = 'set_lead_status' and w.status = 'done'
       and w.created_at > now() - interval '1 day'
     order by w.hubspot_id, w.created_at desc
),
list_contacts as (
    select h.hubspot_id,
           h.properties ->> 'lp_list_id' as list_id,
           h.properties ->> 'hubspot_owner_id' as owner_hs_id,
           coalesce(p.to_status,
                    case when wr.created_at > h.pulled_at then wr.to_status end,
                    h.properties ->> 'hs_lead_status', '') as effective_status
      from {{ source('raw', 'hubspot_records') }} h
      left join pending p on p.hubspot_id = h.hubspot_id
      left join written wr on wr.hubspot_id = h.hubspot_id
     where h.object_type = 'contacts'
       and h.properties ->> 'lp_list_id' is not null
),
per_list as (
    select l.list_id, l.owner_rep_id, l.owner_name, l.segment_name,
           count(c.hubspot_id) as hubspot_contacts,
           coalesce(array_agg(c.hubspot_id order by c.hubspot_id)
                      filter (where c.owner_hs_id = l.owner_hs_id
                                and c.effective_status in ('', 'NEW', 'ATTEMPTED_TO_CONTACT')),
                    '{}') as member_ids
      from lists l
      left join list_contacts c on c.list_id = l.list_id
     group by 1, 2, 3, 4
),
live as (
    select list_id, hubspot_list_id, segment_name as current_name
      from {{ source('core', 'list_segments') }}
     where deleted_at is null
)
select p.list_id,
       case
         when lv.hubspot_list_id is null and cardinality(p.member_ids) > 0                 then 'create'
         when lv.hubspot_list_id is not null and cardinality(p.member_ids) > 0             then 'sync'
         when lv.hubspot_list_id is not null and p.hubspot_contacts > 0                    then 'delete'
       end as action,
       lv.hubspot_list_id,
       p.segment_name,
       lv.current_name,
       p.owner_rep_id,
       p.owner_name,
       p.hubspot_contacts,
       cardinality(p.member_ids) as workable,
       p.member_ids
  from per_list p
  left join live lv on lv.list_id = p.list_id
 where (lv.hubspot_list_id is null and cardinality(p.member_ids) > 0)
    or (lv.hubspot_list_id is not null and (cardinality(p.member_ids) > 0 or p.hubspot_contacts > 0))
