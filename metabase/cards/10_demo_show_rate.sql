-- Demo show rate
select round(100.0 * count(*) filter (where demo_completed)
             / nullif(count(*) filter (where demo_completed or demo_no_show), 0), 1) as show_rate_pct
  from bi.deals
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]];
