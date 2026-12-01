-- Open deals by stage
select current_stage as stage, current_stage_order, count(*) as deals, coalesce(sum(acv), 0) as acv
  from bi.deals
 where is_open
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by 1, 2
 order by current_stage_order;
