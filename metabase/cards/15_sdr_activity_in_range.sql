-- Each SDR's calling activity and meetings booked in the chosen Date range (by call date, Eastern time)
select sdr,
       count(distinct activity_date) filter (where dials > 0)                     as dialing_days,
       sum(dials)                                                                 as dials,
       sum(connects)                                                              as connects,
       round(100.0 * sum(connects) / nullif(sum(dials), 0), 1)                    as connect_rate_pct,
       sum(conversations)                                                         as conversations,
       sum(meetings_booked)                                                       as meetings_booked,
       round(100.0 * sum(meetings_booked) / nullif(sum(dials), 0), 1)             as meetings_per_100_dials
  from bi.daily_activity
 where sdr is not null
   and {{period}}
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by sdr
 order by meetings_booked desc, dials desc;
