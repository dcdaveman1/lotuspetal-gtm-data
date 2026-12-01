-- bi.daily_activity has one row per day x SDR x list; a duplicate would double-count on the dashboard.
select activity_date, sdr, list_id, count(*) as rows
from {{ ref('daily_activity') }}
group by 1, 2, 3
having count(*) > 1
