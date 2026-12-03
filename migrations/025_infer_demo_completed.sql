-- 025: A deal that reaches a stage past the demo (Pilot Scheduled, Pilot no show, Pilot Completed, MSA Sent,
-- Won) counts as a completed demo even if nobody moved it through Demo Completed.
--
-- core.apply_hubspot_sync() writes one meeting-outcome touch per booked meeting. Before this, a
-- meeting_held touch came only from a Demo Completed stage event, so a deal moved straight from Demo
-- Scheduled to Pilot Scheduled was never counted as a demo held (show rate, demos held and the funnel all
-- missed it). Now the held touch uses the Demo Completed time when there is one, and otherwise the time
-- the deal first entered a later stage, with outcome 'Demo Completed (inferred)'. If a real Demo Completed
-- arrives later, the touch's time and outcome are corrected on the next sync.
--
-- core.stage_events is not touched: it still mirrors exactly what HubSpot recorded. The dbt models
-- deal_progress and bi.deals apply the same rule (demo_completed, demo_completed_inferred).
--
-- Closed/Not Moving Ahead does not imply a demo: deals can be lost before one happens.
--
-- Applied as a text replacement on the live function, like 018, so the rest of the function is
-- unchanged. It stops if the expected text isn't found exactly once.

do $mig$
declare
    src text := pg_get_functiondef('core.apply_hubspot_sync'::regproc);
    old_sql text := $old$    select dm.contact_id, dm.company_id, dm.first_lead_id, 'meeting', 'outbound',
           case se.stage when 'demo_completed' then 'meeting_held' else 'meeting_no_show' end,
           case se.stage when 'demo_completed' then 'Demo Completed' else 'Demo No Show' end,
           rp.email, min(se.entered_at), 'hubspot', dm.booking_ref, dm.owner_rep_id
      from _deal_meetings dm
      join core.stage_events se on se.deal_id = dm.deal_id and se.stage in ('demo_completed', 'demo_no_show')
      left join core.reps rp on rp.rep_id = dm.owner_rep_id
     group by dm.contact_id, dm.company_id, dm.first_lead_id, se.stage, rp.email, dm.booking_ref, dm.owner_rep_id
    on conflict (source_system, source_record_id, touch_type) do update set occurred_at = excluded.occurred_at;$old$;
    new_sql text := $new$    select distinct on (dm.booking_ref, o.touch_type)
           dm.contact_id, dm.company_id, dm.first_lead_id, 'meeting', 'outbound',
           o.touch_type, o.outcome, rp.email, o.occurred_at, 'hubspot', dm.booking_ref, dm.owner_rep_id
      from _deal_meetings dm
      cross join lateral (
          -- 025: a later stage implies the demo happened
          select min(se.entered_at) filter (where se.stage = 'demo_completed')                     as completed_at,
                 min(se.entered_at) filter (where se.stage in ('pilot_scheduled', 'pilot_no_show',
                                                                'pilot_completed', 'msa_sent', 'closed_won')) as later_at,
                 min(se.entered_at) filter (where se.stage = 'demo_no_show')                        as no_show_at
            from core.stage_events se
           where se.deal_id = dm.deal_id) st
      cross join lateral (values
          ('meeting_held', case when st.completed_at is not null then 'Demo Completed'
                                else 'Demo Completed (inferred)' end, coalesce(st.completed_at, st.later_at)),
          ('meeting_no_show', 'Demo No Show', st.no_show_at)
      ) o(touch_type, outcome, occurred_at)
      left join core.reps rp on rp.rep_id = dm.owner_rep_id
     where o.occurred_at is not null
     order by dm.booking_ref, o.touch_type, o.occurred_at
    on conflict (source_system, source_record_id, touch_type) do update
        set occurred_at = excluded.occurred_at, outcome = excluded.outcome;$new$;
    hits int := (length(src) - length(replace(src, old_sql, ''))) / length(old_sql);
begin
    if hits <> 1 then
        raise exception '025: expected the meeting-outcome insert exactly once in core.apply_hubspot_sync, found %', hits;
    end if;
    execute replace(src, old_sql, new_sql);
end
$mig$;
