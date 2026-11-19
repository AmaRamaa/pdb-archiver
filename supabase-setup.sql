-- Run in Supabase Dashboard > SQL Editor. SAFE TO RUN AGAIN at any time: it only adds or replaces things and never deletes data.
--
-- Part 1: a private bucket, a table with one row per archived file, and an uploader that can ONLY add files.
-- Part 2: the optional month-end clean-up. It is the only way the uploader can delete anything, and the rule that decides
--         what may be deleted lives HERE on the server (see pdb_prune_plan), so a leaked uploader password can never
--         delete more than the rule allows: only files of a finished month that are neither the first nor the last file
--         of that month.
--
-- The uploader account is the user you create in Authentication > Users. To use another email, change it ONLY here
-- (in pdb_uploader_email) and in secrets.json.
create or replace function public.pdb_uploader_email() returns text
language sql immutable as $$ select 'pdb-uploader@example.com'::text $$;

-- ============================================================ Part 1: storage and insert-only access
-- 1) Private bucket that holds the files themselves.
insert into storage.buckets (id, name, public)
values ('pdb-archive', 'pdb-archive', false)
on conflict (id) do nothing;

-- 2) One row per archived file (the file itself lives in the bucket).
create table if not exists public.pdb_files (
  id                 bigint generated always as identity primary key,
  file_name          text        not null,
  storage_path       text        not null unique,
  size_bytes         bigint      not null,
  sha256             text        not null,
  source_modified_at timestamptz not null,
  source_pc          text,
  uploaded_at        timestamptz not null default now()
);
alter table public.pdb_files enable row level security;
-- set by the month-end clean-up when the file itself has been removed from the bucket (the row stays as a record)
alter table public.pdb_files add column if not exists pruned_at timestamptz;

-- 3) Insert-only access for the uploader account.
drop policy if exists "pdb uploader can add files" on storage.objects;
create policy "pdb uploader can add files"
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'pdb-archive'
    and (select auth.jwt() ->> 'email') = public.pdb_uploader_email()
  );

drop policy if exists "pdb uploader can add rows" on public.pdb_files;
create policy "pdb uploader can add rows"
  on public.pdb_files for insert to authenticated
  with check ((select auth.jwt() ->> 'email') = public.pdb_uploader_email());

-- ============================================================ Part 2: month-end clean-up (server-side rule)
-- The local date and time of every archived file is part of its stored name:
--   [folder/]yyyy/MM/<name>_<yyyyMMdd_HHmmss>_<hash8><ext>      e.g. 2026/10/NIGHTLY231020260000_20261023_000004_8a51c852.pdb
-- so "which month does a file belong to" never depends on time zones.
create or replace function public.pdb_file_stamp(p_path text) returns text
language sql immutable set search_path = public as $$
  select substring(p_path from '_([0-9]{8}_[0-9]{6})_[0-9a-f]{8}(?:\.[^/]*)?$')
$$;

-- A month is only "finished" once it is over in EVERY time zone (UTC-12 is the last one to roll over).
create or replace function public.pdb_prune_floor() returns text
language sql stable set search_path = public as $$
  select to_char((now() at time zone 'utc') - interval '12 hours', 'YYYYMM')
$$;

-- THE RULE. For every finished month that has more than 2 files: keep the first and the last file (by their own date),
-- everything else is 'delete'. Months with 1-2 files, the current month, test data (_tests/) and files whose name has no
-- date are never listed. Only the uploader account can see anything here.
create or replace function public.pdb_prune_plan()
returns table (storage_path text, month text, action text, size_bytes bigint)
language sql security definer stable cost 1000 set search_path = public as $$
  with f as (
    select p.storage_path as sp, p.size_bytes as sz,
           public.pdb_file_stamp(p.storage_path) as stamp,
           regexp_replace(p.storage_path, '[0-9]{4}/[0-9]{2}/[^/]*$', '') as series
    from public.pdb_files p
    where p.pruned_at is null
      and p.storage_path !~ '(^|/)_tests/'
      and (select auth.jwt() ->> 'email') = public.pdb_uploader_email()
      -- a file that is already gone from the bucket (for example deleted by hand) is not listed any more
      and exists (select 1 from storage.objects o where o.bucket_id = 'pdb-archive' and o.name = p.storage_path)
  ), g as (
    select f.*,
           substring(f.stamp from 1 for 6) as mon,
           row_number() over (partition by f.series, substring(f.stamp from 1 for 6) order by f.stamp asc,  f.sp asc)  as r_first,
           row_number() over (partition by f.series, substring(f.stamp from 1 for 6) order by f.stamp desc, f.sp desc) as r_last,
           count(*)     over (partition by f.series, substring(f.stamp from 1 for 6)) as n
    from f
    where f.stamp is not null
  )
  select g.sp, g.mon,
         case when g.r_first = 1 then 'keep-first' when g.r_last = 1 then 'keep-last' else 'delete' end,
         g.sz
  from g
  where g.n > 2 and g.mon < public.pdb_prune_floor()
  order by g.mon, g.stamp, g.sp
$$;

create or replace function public.pdb_can_prune(p_path text) returns boolean
language sql security definer stable cost 1000 set search_path = public as $$
  select exists (select 1 from public.pdb_prune_plan() x where x.storage_path = p_path and x.action = 'delete')
$$;

-- Called after files were removed from the bucket: records that in the table. It only accepts rows whose file really is gone from
-- the bucket (so it can never be used to hide a file that still exists), and only from the uploader account.
create or replace function public.pdb_mark_pruned(p_paths text[]) returns integer
language sql security definer volatile set search_path = public as $$
  with u as (
    update public.pdb_files f set pruned_at = now()
    where f.storage_path = any (p_paths)
      and f.pruned_at is null
      and (select auth.jwt() ->> 'email') = public.pdb_uploader_email()
      and not exists (select 1 from storage.objects o where o.bucket_id = 'pdb-archive' and o.name = f.storage_path)
    returning 1
  )
  select count(*)::integer from u
$$;

revoke all on function public.pdb_prune_plan()          from public, anon;
revoke all on function public.pdb_can_prune(text)       from public, anon;
revoke all on function public.pdb_mark_pruned(text[])   from public, anon;
grant execute on function public.pdb_prune_plan()        to authenticated;
grant execute on function public.pdb_can_prune(text)     to authenticated;
grant execute on function public.pdb_mark_pruned(text[]) to authenticated;

-- The uploader may delete (and, because a delete also has to read the row, see) ONLY files the rule marks 'delete'.
-- The first and last file of a month, the current month and everything else stay untouchable and invisible to it.
drop policy if exists "pdb uploader can see prunable files" on storage.objects;
create policy "pdb uploader can see prunable files"
  on storage.objects for select to authenticated
  using (
    bucket_id = 'pdb-archive'
    and (select auth.jwt() ->> 'email') = public.pdb_uploader_email()
    and public.pdb_can_prune(name)
  );

drop policy if exists "pdb uploader can prune finished months" on storage.objects;
create policy "pdb uploader can prune finished months"
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'pdb-archive'
    and (select auth.jwt() ->> 'email') = public.pdb_uploader_email()
    and public.pdb_can_prune(name)
  );
