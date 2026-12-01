-- SDR x list
select sdr, list_id, delivered_on, dials, connects, connect_rate_pct, conversations, meetings_booked
  from bi.sdr_lists
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 order by sdr, delivered_on desc;
