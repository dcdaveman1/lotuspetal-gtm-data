-- Today so far
select sum(dials) as dials, sum(connects) as connects, sum(conversations) as conversations,
       sum(meetings_booked) as meetings_booked
  from bi.daily_activity
 where activity_date = (now() at time zone 'America/New_York')::date
   [[and sdr = {{sdr}}]];
