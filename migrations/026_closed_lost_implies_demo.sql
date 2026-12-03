-- 026: Closed/Not Moving Ahead also counts as a completed demo (Dave, 2026-12-03: "that's why we have Demo
-- No Show"), extending 025. The one exception: a deal whose stage right before Closed/Not Moving Ahead was
-- Demo No Show never had its demo, so it stays a no-show.
--
-- Same text-replacement approach as 018 and 025; stops if the 025 block isn't found exactly once.
-- The dbt side is the macro implies_demo() used by deal_progress.

do $mig$
declare
    src text := pg_get_functiondef('core.apply_hubspot_sync'::regproc);
    old_sql text := $old$          select min(se.entered_at) filter (where se.stage = 'demo_completed')                     as completed_at,
                 min(se.entered_at) filter (where se.stage in ('pilot_scheduled', 'pilot_no_show',
                                                                'pilot_completed', 'msa_sent', 'closed_won')) as later_at,
                 min(se.entered_at) filter (where se.stage = 'demo_no_show')                        as no_show_at
            from core.stage_events se
           where se.deal_id = dm.deal_id) st$old$;
    new_sql text := $new$          -- 026: closed lost counts too, unless the stage right before it was Demo No Show
          select min(e.entered_at) filter (where e.stage = 'demo_completed')                        as completed_at,
                 min(e.entered_at) filter (where e.stage in ('pilot_scheduled', 'pilot_no_show',
                                                              'pilot_completed', 'msa_sent', 'closed_won')
                                              or (e.stage = 'closed_lost'
                                                  and e.prev_stage is distinct from 'demo_no_show'))  as later_at,
                 min(e.entered_at) filter (where e.stage = 'demo_no_show')                           as no_show_at
            from (select se.stage, se.entered_at,
                         lag(se.stage) over (order by se.entered_at, se.event_id) as prev_stage
                    from core.stage_events se
                   where se.deal_id = dm.deal_id) e) st$new$;
    hits int := (length(src) - length(replace(src, old_sql, ''))) / length(old_sql);
begin
    if hits <> 1 then
        raise exception '026: expected the 025 stage block exactly once in core.apply_hubspot_sync, found %', hits;
    end if;
    execute replace(src, old_sql, new_sql);
end
$mig$;
