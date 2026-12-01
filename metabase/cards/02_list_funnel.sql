-- List funnel (pick one list with the List filter)
select step, count from (
    select 1 as ord, 'Leads delivered' as step, sum(leads)            as count from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 2, 'Leads dialed',     sum(leads_dialed)    from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 3, 'Leads connected',  sum(leads_connected) from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 4, 'Meetings booked',  sum(meetings_booked) from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 5, 'Demos held',       sum(meetings_held)   from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 6, 'Pilots scheduled', sum(pilots_scheduled) from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 7, 'MSAs sent',        sum(msas_sent)       from bi.lists where true [[and list_id = {{list_id}}]]
    union all select 8, 'Contracts won',    sum(wins)            from bi.lists where true [[and list_id = {{list_id}}]]
) f
order by ord;
