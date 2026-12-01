-- Meetings per 100 dials by list
select list_id, meetings_per_100_dials, dials
  from bi.lists
 where dials > 0
   [[and sdr = {{sdr}}]]
 order by meetings_per_100_dials desc;
