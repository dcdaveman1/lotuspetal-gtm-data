-- Daily dials, connects and meetings (Date range filter; empty shows everything)
select activity_date, sum(dials) as dials, sum(connects) as connects,
       sum(conversations) as conversations, sum(meetings_booked) as meetings_booked
  from bi.daily_activity
 where {{period}}
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by 1
 order by 1;
