-- bi.daily_activity: team-facing view for Metabase (021). Read by bi_reader; no phones or emails.
select (t.occurred_at at time zone 'America/New_York')::date                       as activity_date,
       r.full_name                                                                  as sdr,
       ll.list_id,
       sl.source_name                                                               as list_name,
       count(*) filter (where t.touch_type = 'dial')                                 as dials,
       count(*) filter (where t.touch_type = 'no_answer')                            as no_answers,
       count(*) filter (where t.touch_type = 'voicemail')                            as voicemails,
       count(*) filter (where t.touch_type = 'wrong_number')                         as wrong_numbers,
       count(*) filter (where t.touch_type = 'connect')                              as connects,
       count(*) filter (where t.touch_type = 'connect' and t.duration_sec >= 60)     as conversations,
       count(*) filter (where t.touch_type = 'meeting_booked')                       as meetings_booked
  from {{ source('core', 'touches') }} t
  left join {{ source('core', 'reps') }} r          on r.rep_id = t.rep_id
  left join {{ source('core', 'list_leads') }} ll   on ll.lead_id = t.lead_id
  left join {{ source('core', 'source_lists') }} sl on sl.list_id = ll.list_id
 where t.channel = 'call'
 group by 1, 2, 3, 4
