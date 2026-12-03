-- Outcome mix by week (Date range filter)
select date_trunc('week', activity_date)::date as week,
       sum(no_answers) as no_answer, sum(voicemails) as voicemail, sum(wrong_numbers) as wrong_number,
       sum(connects) as connect
  from bi.daily_activity
 where {{period}}
   [[and sdr = {{sdr}}]]
   [[and list_id = {{list_id}}]]
 group by 1
 order by 1;
