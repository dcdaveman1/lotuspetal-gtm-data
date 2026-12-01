-- Deal list
select deal_name, sdr, list_id, current_stage, demo_scheduled_at, demo_completed_at,
       pilot_scheduled_at, msa_sent_at, won_at, acv, is_open, hubspot_url
  from bi.deals
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 order by created_at desc;
