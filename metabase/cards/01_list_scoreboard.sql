-- List scoreboard
select list_id, sdr, delivered_on, leads, leads_dialed, pct_dialed, dials,
       leads_connected, connect_rate_pct, conversations, meetings_booked, meeting_rate_pct,
       meetings_per_100_dials, meetings_held, no_shows, show_rate_pct,
       pilots_scheduled, msas_sent, wins, won_acv, unresponsive_leads
  from bi.lists
 where true
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 order by delivered_on desc, list_id;
