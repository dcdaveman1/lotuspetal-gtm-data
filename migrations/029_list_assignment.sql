-- 029: Automatic list assignment (step 3 of automated ingestion).
--
-- A new list goes to the next SDR in a fixed rotation who has room: fewer undialed leads than the cap
-- (core.sync_settings 'assignment_backlog_cap', 300). Rotation spreads list types across SDRs, so lists
-- and SDRs can be compared fairly. Overrides:
--   - a file dropped in inbox/<sdr email>/ goes to that SDR (assigned_by = 'override');
--   - if every SDR is over the cap, the list goes to the one with the smallest backlog
--     (assigned_by = 'all_over_cap') and the load report says so; nothing is held back.
-- A list that already has an owner (a _v2 correction, an _accounts or _signals file) stays with them.
--
-- core.assign_and_load(list_id, override_email) picks the owner and runs core.load_list in one call; the
-- list-ingest Edge Function uses it. Manual loads can keep calling core.load_list with an email.
--
-- Undialed backlog = leads assigned to the SDR, not suppressed, with a contact, and no dial yet.
-- Rotation = SDRs with role 'sdr', no ended_on and in_rotation, ordered by when they were added.

alter table core.reps add column if not exists in_rotation boolean not null default true;
comment on column core.reps.in_rotation is 'Takes new lists in the automatic rotation (029). Set false to pause someone.';

alter table core.source_lists add column if not exists assigned_by text
    check (assigned_by in ('rotation', 'override', 'all_over_cap', 'manual'));
comment on column core.source_lists.assigned_by is
    'How the owner was chosen (029): rotation, override (SDR folder), all_over_cap (smallest backlog), manual.';
update core.source_lists set assigned_by = 'manual' where assigned_by is null and owner_rep_id is not null;

insert into core.sync_settings (setting, enabled, value, note)
values ('assignment_backlog_cap', true, '300',
        'An SDR with this many undialed leads or more is skipped in the list rotation (029)')
on conflict (setting) do nothing;

create or replace function core.rep_backlog(p_rep_id uuid)
returns bigint
language sql stable
as $$
    select count(*)
      from core.lead_assignments la
      join core.list_leads ll on ll.lead_id = la.lead_id
     where la.rep_id = p_rep_id
       and la.unassigned_at is null
       and ll.contact_id is not null
       and ll.suppressed_reason is null
       and not exists (select 1 from core.touches t where t.lead_id = la.lead_id and t.touch_type = 'dial')
$$;

-- Who should own this list? Returns one row: rep, email, name, reason, that rep's backlog and the cap.
create or replace function core.pick_list_owner(p_list_id text, p_override_email text default null)
returns table (rep_id uuid, email text, full_name text, reason text, backlog bigint, cap int)
language plpgsql stable
as $$
#variable_conflict use_column
declare
    v_cap   int := coalesce((select value::int from core.sync_settings
                              where setting = 'assignment_backlog_cap' and enabled), 300);
    v_last  uuid;
begin
    -- already owned: keep it
    return query
        select r.rep_id, r.email, r.full_name, 'existing'::text, core.rep_backlog(r.rep_id), v_cap
          from core.source_lists sl join core.reps r on r.rep_id = sl.owner_rep_id
         where sl.list_id = p_list_id and sl.owner_rep_id is not null;
    if found then return; end if;

    if nullif(btrim(p_override_email), '') is not null then
        return query
            select r.rep_id, r.email, r.full_name, 'override'::text, core.rep_backlog(r.rep_id), v_cap
              from core.reps r
             where lower(r.email) = lower(btrim(p_override_email)) and r.ended_on is null;
        if not found then
            raise exception 'No active rep with email %. Check the SDR folder name.', p_override_email;
        end if;
        return;
    end if;

    -- the SDR who got the last list by rotation (or by the all-over-cap fallback)
    select sl.owner_rep_id into v_last
      from core.source_lists sl
     where sl.assigned_by in ('rotation', 'all_over_cap')
     order by sl.owner_assigned_at desc nulls last
     limit 1;

    return query
    with sdrs as (
        select r.rep_id, r.email, r.full_name,
               row_number() over (order by r.created_at, r.full_name) as pos,
               core.rep_backlog(r.rep_id) as backlog
          from core.reps r
         where r.role = 'sdr' and r.ended_on is null and r.in_rotation
    ),
    n as (select count(*) as total, coalesce(max(s0.pos) filter (where s0.rep_id = v_last), 0) as last_pos from sdrs s0),
    ordered as (   -- rotation order, starting just after the last SDR who got a list
        select s.*, (s.pos - n.last_pos - 1 + n.total) % n.total as turn
          from sdrs s, n
    )
    (select o.rep_id, o.email, o.full_name, 'rotation'::text, o.backlog, v_cap
       from ordered o where o.backlog < v_cap order by o.turn limit 1)
    union all
    (select o.rep_id, o.email, o.full_name, 'all_over_cap'::text, o.backlog, v_cap
       from ordered o
      where not exists (select 1 from ordered x where x.backlog < v_cap)
      order by o.backlog, o.turn limit 1);
    if not found then
        raise exception 'No SDR is in the rotation (core.reps: role sdr, no ended_on, in_rotation).';
    end if;
end
$$;

-- Pick the owner, load the list, record how it was assigned. Returns the owner and load_list's metrics.
create or replace function core.assign_and_load(p_list_id text, p_override_email text default null)
returns jsonb
language plpgsql
as $$
declare
    o        record;
    v_metrics jsonb;
begin
    select * into o from core.pick_list_owner(p_list_id, p_override_email);

    select jsonb_object_agg(m.metric, m.value) into v_metrics
      from core.load_list(p_list_id, o.email) m;

    update core.source_lists sl
       set assigned_by = o.reason
     where sl.list_id = p_list_id and o.reason <> 'existing' and sl.assigned_by is null;

    return jsonb_build_object('list_id', p_list_id, 'owner_email', o.email, 'owner_name', o.full_name,
                              'reason', o.reason, 'owner_backlog_before', o.backlog, 'cap', o.cap,
                              'metrics', v_metrics);
end
$$;

revoke execute on function core.rep_backlog(uuid) from public, anon, authenticated;
revoke execute on function core.pick_list_owner(text, text) from public, anon, authenticated;
revoke execute on function core.assign_and_load(text, text) from public, anon, authenticated;
