-- Meetings booked per week, per SDR (Date range filter; weeks start Monday)
select date_trunc('week', activity_date)::date as week, sdr, sum(meetings_booked) as meetings_booked
  from bi.daily_activity
 where sdr is not null
   and {{period}}
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by 1, 2
 order by 1, 2;
