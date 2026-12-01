-- Stage reach: how many deals got to each stage
select step, count from (
    select 1 as ord, 'Demo scheduled'  as step, count(*)                                     as count from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 2, 'Demo completed',  count(*) filter (where demo_completed)  from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 3, 'Pilot scheduled', count(*) filter (where pilot_scheduled) from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 4, 'Pilot completed', count(*) filter (where pilot_completed) from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 5, 'MSA sent',        count(*) filter (where msa_sent)        from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
    union all select 6, 'Contract won',    count(*) filter (where won)             from bi.deals where true [[and sdr = {{sdr}}]] [[and list_id = {{list_id}}]]
) f
order by ord;
