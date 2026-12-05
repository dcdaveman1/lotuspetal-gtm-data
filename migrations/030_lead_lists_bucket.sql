-- 030: The list drop: a private Storage bucket the list team uploads delivery CSVs into.
--
--   lead-lists/
--     inbox/<file>.csv                 new list, assigned by rotation (029)
--     inbox/<sdr email>/<file>.csv     new list, assigned to that SDR (override)
--     processing/                      claimed by list-ingest while it works (also its lock)
--     processed/   rejected/           the file after loading, by outcome
--     reports/<file>.json              what happened: rows, errors, owner; the upload page shows these
--
-- Who can do what:
--   - Only people on core.list_uploaders (signed in to Supabase Auth) can upload, and only into inbox/.
--     They can read everything in the bucket (their reports). No one but the service role can move,
--     overwrite or delete files.
--   - The list-ingest Edge Function uses the service role.
-- public.is_list_uploader() and public.list_upload_sdrs() are the only things the upload page calls.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('lead-lists', 'lead-lists', false, 20 * 1024 * 1024,
        array['text/csv', 'application/vnd.ms-excel', 'text/plain', 'application/json', 'application/octet-stream'])
on conflict (id) do nothing;

create table if not exists core.list_uploaders (
    email     text primary key check (email = lower(btrim(email))),
    name      text,
    added_at  timestamptz not null default now()
);
comment on table core.list_uploaders is 'Who may upload delivery CSVs to the lead-lists bucket (030). Emails in lower case.';
alter table core.list_uploaders enable row level security;
create policy dbt_runner_read on core.list_uploaders for select to dbt_runner using (true);
revoke all on core.list_uploaders from anon, authenticated;

insert into core.list_uploaders (email, name) values ('david.choi@lotuspetal.ai', 'David Choi')
on conflict (email) do nothing;

-- Is the signed-in user on the allowlist?
create or replace function public.is_list_uploader()
returns boolean
language sql stable security definer
set search_path = ''
as $$
    select exists (select 1 from core.list_uploaders u
                    where u.email = lower(coalesce(auth.jwt() ->> 'email', '')))
$$;
revoke execute on function public.is_list_uploader() from public, anon;
grant execute on function public.is_list_uploader() to authenticated;

-- The SDRs the upload page offers for a manual assignment (only to uploaders).
create or replace function public.list_upload_sdrs()
returns table (full_name text, email text)
language sql stable security definer
set search_path = ''
as $$
    select r.full_name, r.email
      from core.reps r
     where r.role = 'sdr' and r.ended_on is null and public.is_list_uploader()
     order by r.full_name
$$;
revoke execute on function public.list_upload_sdrs() from public, anon;
grant execute on function public.list_upload_sdrs() to authenticated;

create policy "lead-lists: uploaders add files to inbox"
    on storage.objects for insert to authenticated
    with check (bucket_id = 'lead-lists'
                and (storage.foldername(name))[1] = 'inbox'
                and public.is_list_uploader());

create policy "lead-lists: uploaders read the bucket"
    on storage.objects for select to authenticated
    using (bucket_id = 'lead-lists' and public.is_list_uploader());
