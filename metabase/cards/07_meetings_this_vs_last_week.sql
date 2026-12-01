-- Meetings booked this week vs last week, per SDR
select sdr,
       case when activity_date >= date_trunc('week', current_date)::date then 'This week' else 'Last week' end as week,
       sum(meetings_booked) as meetings_booked
  from bi.daily_activity
 where activity_date >= (date_trunc('week', current_date) - interval '7 days')::date
   [[and sdr = {{sdr}}]]
 group by 1, 2
 order by 1, 2 desc;
