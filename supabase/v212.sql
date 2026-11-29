-- =====================================================================
-- The Little Wings — v2.12 (additive only; no existing rows are changed)
--   * progress_notes   per-student, per-term skill ratings + teacher remark
--                      (class-scoped RLS like marks). Parents read only their
--                      own child's notes that are marked "shared", through
--                      parent_progress_notes().
--   * reminder_log     every fee reminder (WhatsApp opened, phone alert, auto)
--                      — channel 'wa_api' is reserved for a future WhatsApp
--                      Business API sender. Admin only.
--   * reminder_runs    the monthly reminder list prepared automatically
--                      (one row per month). Admin read only; written by lw-push.
--   * admin phone alerts: after-insert triggers on enquiries and payments call
--                      lw-push through pg_net with an internal secret (kept in
--                      Supabase Vault, never in the repo or the browser).
--   * pg_cron job "lw-auto-reminders" (09:00 IST daily) asks lw-push to prepare
--                      the month's reminder list on the admin's chosen day.
--   Secrets (VAPID keys, internal secret) are stored in Vault as
--   lw_vapid_public, lw_vapid_private, lw_internal_secret (set separately).
-- =====================================================================

-- ---------- progress notes (class-scoped) ----------
create table if not exists public.progress_notes (
  id text primary key check (length(id) between 1 and 140),
  class_id text not null check (class_id in ('toddlers', 'nursery', 'lkg', 'ukg')),
  data jsonb not null default '{}'::jsonb,
  deleted boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid
);
create index if not exists progress_notes_updated_at_idx on public.progress_notes (updated_at);
create index if not exists progress_notes_class_idx on public.progress_notes (class_id);
create index if not exists progress_notes_student_idx on public.progress_notes ((data ->> 'studentId'));
drop trigger if exists touch_progress_notes on public.progress_notes;
create trigger touch_progress_notes before insert or update on public.progress_notes for each row execute function app.touch();
revoke all on public.progress_notes from anon;
grant select, insert, update, delete on public.progress_notes to authenticated;
alter table public.progress_notes enable row level security;
drop policy if exists progress_notes_select on public.progress_notes;
create policy progress_notes_select on public.progress_notes for select to authenticated using ((select app.is_admin()) or class_id = (select app.my_class()));
drop policy if exists progress_notes_insert on public.progress_notes;
create policy progress_notes_insert on public.progress_notes for insert to authenticated with check ((select app.is_admin()) or class_id = (select app.my_class()));
drop policy if exists progress_notes_update on public.progress_notes;
create policy progress_notes_update on public.progress_notes for update to authenticated using ((select app.is_admin()) or class_id = (select app.my_class())) with check ((select app.is_admin()) or class_id = (select app.my_class()));
drop policy if exists progress_notes_delete on public.progress_notes;
create policy progress_notes_delete on public.progress_notes for delete to authenticated using ((select app.is_admin()) or class_id = (select app.my_class()));
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'progress_notes') then
    alter publication supabase_realtime add table public.progress_notes;
  end if;
end $$;

create or replace function app.parent_progress_notes(p_student text)
returns table (id text, term text, year text, day text, skills jsonb, ratings jsonb, remark text, teacher text, class_id text)
language sql stable security definer set search_path = '' as $$
  select n.id, left(coalesce(n.data ->> 'term', ''), 40), left(coalesce(n.data ->> 'year', ''), 20), n.data ->> 'date',
         coalesce(n.data -> 'skills', '[]'::jsonb), coalesce(n.data -> 'ratings', '{}'::jsonb),
         left(coalesce(n.data ->> 'remark', ''), 1500), left(coalesce(n.data ->> 'teacher', ''), 80), n.class_id
  from public.progress_notes n
  where app.parent_owns(p_student) and not n.deleted
    and n.data ->> 'studentId' = p_student and n.data -> 'shared' = 'true'::jsonb
  order by n.data ->> 'date' desc nulls last, n.updated_at desc
  limit 30
$$;
create or replace function public.parent_progress_notes(p_student text)
returns table (id text, term text, year text, day text, skills jsonb, ratings jsonb, remark text, teacher text, class_id text)
language sql stable security invoker set search_path = '' as $$ select * from app.parent_progress_notes(p_student) $$;
revoke all on function app.parent_progress_notes(text) from public, anon;
grant execute on function app.parent_progress_notes(text) to authenticated;
revoke all on function public.parent_progress_notes(text) from public, anon;
grant execute on function public.parent_progress_notes(text) to authenticated;

-- ---------- reminder log + monthly runs ----------
create table if not exists public.reminder_log (
  id bigint generated always as identity primary key,
  student_id text not null check (length(student_id) between 1 and 140),
  month text not null check (month ~ '^[0-9]{4}-[0-9]{2}$'),
  channel text not null check (channel in ('whatsapp', 'push', 'auto_push', 'wa_api')),
  status text not null default 'opened' check (status in ('opened', 'sent', 'failed', 'skipped', 'queued')),
  amount numeric check (amount is null or amount >= 0),
  lang text check (lang is null or lang in ('en', 'te', 'both')),
  detail text check (detail is null or length(detail) <= 300),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists reminder_log_created_idx on public.reminder_log (created_at);
create index if not exists reminder_log_student_idx on public.reminder_log (student_id);
revoke all on public.reminder_log from anon;
grant select, insert on public.reminder_log to authenticated;
alter table public.reminder_log enable row level security;
drop policy if exists reminder_log_admin_select on public.reminder_log;
create policy reminder_log_admin_select on public.reminder_log for select to authenticated using ((select app.is_admin()));
drop policy if exists reminder_log_admin_insert on public.reminder_log;
create policy reminder_log_admin_insert on public.reminder_log for insert to authenticated
  with check ((select app.is_admin()) and created_by = (select auth.uid()) and channel in ('whatsapp', 'push'));

create table if not exists public.reminder_runs (
  month text primary key check (month ~ '^[0-9]{4}-[0-9]{2}$'),
  data jsonb not null default '[]'::jsonb,
  count integer not null default 0,
  total numeric not null default 0,
  admin_sent integer not null default 0,
  parents_sent integer not null default 0,
  source text not null default 'auto' check (source in ('auto', 'manual')),
  created_at timestamptz not null default now()
);
revoke all on public.reminder_runs from anon;
grant select on public.reminder_runs to authenticated;
alter table public.reminder_runs enable row level security;
drop policy if exists reminder_runs_admin_select on public.reminder_runs;
create policy reminder_runs_admin_select on public.reminder_runs for select to authenticated using ((select app.is_admin()));

-- ---------- server-only helpers (called by lw-push with the service key) ----------
-- Students with a pending balance today (same calculation as the Sheet / Parents app).
create or replace function public.lw_reminder_list()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(x order by (x ->> 'total')::numeric desc), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', s.id, 'name', left(coalesce(s.data ->> 'name', ''), 80), 'classId', s.class_id,
      'section', left(coalesce(s.data ->> 'section', ''), 10), 'enrollNo', s.enroll_no,
      'parent', left(coalesce(nullif(s.data ->> 'parentName', ''), nullif(s.data ->> 'guardianName', ''), nullif(s.data ->> 'motherName', ''), nullif(s.data ->> 'fatherName', ''), ''), 80),
      'phone', left(coalesce(nullif(s.data ->> 'whatsapp', ''), nullif(s.data ->> 'phone', ''), nullif(s.data ->> 'guardianPhone', ''), nullif(s.data ->> 'motherPhone', ''), nullif(s.data ->> 'fatherPhone', ''), ''), 20),
      'total', f.total_due, 'now', f.this_month_due) as x
    from public.students s
    cross join lateral app.sheet_fee_row(s.id) f
    where not s.deleted and coalesce(s.data ->> 'status', '') not in ('Left', 'Inactive') and f.total_due > 0
    limit 2000) q
$$;
-- VAPID keys + internal secret from Vault (service role only).
create or replace function public.lw_push_secrets()
returns table (vapid_public text, vapid_private text, internal_secret text)
language sql stable security definer set search_path = '' as $$
  select (select d.decrypted_secret from vault.decrypted_secrets d where d.name = 'lw_vapid_public' limit 1),
         (select d.decrypted_secret from vault.decrypted_secrets d where d.name = 'lw_vapid_private' limit 1),
         (select d.decrypted_secret from vault.decrypted_secrets d where d.name = 'lw_internal_secret' limit 1)
$$;
revoke all on function public.lw_reminder_list(), public.lw_push_secrets() from public, anon, authenticated;
grant execute on function public.lw_reminder_list(), public.lw_push_secrets() to service_role;

-- Fire-and-forget call to lw-push (never blocks or rolls back a save).
create or replace function app.push_internal(p_kind text, p_ref text)
returns void language plpgsql security definer set search_path = '' as $$
declare sec text;
begin
  begin
    select d.decrypted_secret into sec from vault.decrypted_secrets d where d.name = 'lw_internal_secret' limit 1;
    if sec is null then return; end if;
    perform net.http_post(
      url := 'https://juurtxcmvvkoxegehiod.supabase.co/functions/v1/lw-push',
      body := jsonb_build_object('action', 'internal', 'kind', p_kind, 'ref', left(p_ref, 140)),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-lw-internal', sec),
      timeout_milliseconds := 8000);
  exception when others then null;
  end;
end $$;
revoke all on function app.push_internal(text, text) from public, anon, authenticated;

-- New website enquiry / new payment -> admin phone alert (only for recent dates, so a backup
-- restore never floods the admin with alerts; lw-push also de-duplicates).
create or replace function app.push_on_insert()
returns trigger language plpgsql security definer set search_path = '' as $$
declare d text := to_char(((now() at time zone 'Asia/Kolkata')::date - 2), 'YYYY-MM-DD');
begin
  if new.deleted then return null; end if;
  if tg_table_name = 'enquiries' and (new.data ->> 'source' = 'Website' or new.data -> 'web' = 'true'::jsonb)
     and coalesce(new.data ->> 'date', to_char(now() at time zone 'Asia/Kolkata', 'YYYY-MM-DD')) >= d then
    perform app.push_internal('enquiry', new.id);
  elsif tg_table_name = 'payments' and coalesce(new.data ->> 'paidOn', '') >= d then
    perform app.push_internal('payment', new.id);
  end if;
  return null;
end $$;
revoke all on function app.push_on_insert() from public, anon, authenticated;
drop trigger if exists zz_push_alert on public.enquiries;
create trigger zz_push_alert after insert on public.enquiries for each row execute function app.push_on_insert();
drop trigger if exists zz_push_alert on public.payments;
create trigger zz_push_alert after insert on public.payments for each row execute function app.push_on_insert();

-- ---------- daily check for the automatic monthly reminder ----------
create extension if not exists pg_cron;
select cron.schedule('lw-auto-reminders', '30 3 * * *',
  $c$select app.push_internal('monthly', to_char(now() at time zone 'Asia/Kolkata', 'YYYY-MM-DD'))$c$);
