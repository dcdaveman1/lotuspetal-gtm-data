-- Where each list's leads stand
select list_id, stage, count(*) as leads
  from bi.leads
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by list_id, stage
 order by list_id, stage;
