-- bi.sdr_lists: team-facing view for Metabase (021). Read by bi_reader; no phones or emails.
select rbl.full_name as sdr, rbl.list_id, sl.source_name as list_name, sl.delivered_at as delivered_on,
       rbl.dials, rbl.connects, rbl.conversations, rbl.meetings_booked, rbl.connect_rate_pct,
       rbl.meetings_per_100_connects
  from {{ ref('rep_by_list') }} rbl
  left join {{ source('core', 'source_lists') }} sl on sl.list_id = rbl.list_id
