-- SDR scorecard
select sdr, dials, dialing_days, dials_per_day, connects, connect_rate_pct, conversations,
       meetings_booked, meetings_per_100_dials, meetings_held, no_shows, show_rate_pct,
       pilots_sourced, wins_sourced, won_acv_sourced
  from bi.sdrs
 where true [[and sdr = {{sdr}}]]
 order by meetings_booked desc, dials desc;
