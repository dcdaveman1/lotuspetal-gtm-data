-- bi.sdrs: team-facing view for Metabase (021). Read by bi_reader; no phones or emails.
select full_name as sdr, role, dials, connects, conversations, dialing_days, dials_per_day,
       connect_rate_pct, meetings_booked, meetings_per_100_dials, meetings_held, no_shows, show_rate_pct,
       pilots_sourced, wins_sourced, won_acv_sourced
  from {{ ref('rep_scorecard') }}
