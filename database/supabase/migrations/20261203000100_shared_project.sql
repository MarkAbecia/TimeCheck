-- Shared Supabase project (ADR 0010). One free project serves several apps, so each app keeps to its own corner:
--   * TimeCheck's tables, types, view and functions move from `public` to the `timecheck` schema.
--   * Hangfire's schema becomes `timecheck_hangfire`.
--   * Files go to one private `timecheck` bucket, one folder per kind (devotions/, exports/, avatars/).
--   * `platform` is the one schema every app shares: who may use which app, with which platform role. Supabase Auth is
--     already shared by every app in the project, so this is the central RBAC directory.
-- Objects are listed by name, never "everything in public", because other apps may own objects there.

-- ---------- timecheck schema ----------
create schema if not exists timecheck;
revoke all on schema timecheck from public, anon, authenticated;
grant usage on schema timecheck to timecheck_app;

do $$
declare t text;
begin
  foreach t in array array['churches','app_users','cell_groups','group_memberships','event_types','events','event_audiences',
    'attendance','devotions','invites','role_changes','member_status_changes','notifications','report_jobs','audit_logs',
    'push_subscriptions']
  loop
    execute format('alter table public.%I set schema timecheck', t); -- indexes, triggers, policies and owned sequences follow
  end loop;
  foreach t in array array['user_role','member_status','gender','event_category','event_cadence','event_scope',
    'attendance_status','devotion_slot','ai_status','invite_status','report_job_status']
  loop
    execute format('alter type public.%I set schema timecheck', t);
  end loop;
end $$;

alter view public.attendance_facts set schema timecheck; -- a view keeps references by OID, so its body follows
alter function public.set_updated_at() set schema timecheck;
alter function public.audit_logs_block_update() set schema timecheck;
alter function public.revoke_auth_sessions(uuid) set schema timecheck;
alter function public.events_no_sunday_morning_prayer() set schema timecheck;
alter function public.tables_without_rls() set schema timecheck;
alter function public.create_church(text, text) set schema timecheck;
alter function public.purge_audit_logs(uuid, timestamptz) set schema timecheck;

-- Function bodies are stored as text, so the ones that name a table are rewritten (grants survive create or replace).
create or replace function timecheck.events_no_sunday_morning_prayer() returns trigger
language plpgsql as $$
begin
  if extract(dow from new.occurs_on) = 0
     and exists (select 1 from timecheck.event_types et where et.id = new.event_type_id and et.code = 'MORNING_PRAYER') then
    raise exception 'MORNING_PRAYER cannot occur on Sunday' using errcode = 'check_violation';
  end if;
  return new;
end $$;

create or replace function timecheck.tables_without_rls() returns setof text
language sql stable as $$
  select c.relname::text from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname in ('timecheck', 'platform') and c.relkind = 'r' and not c.relrowsecurity
$$;

create or replace function timecheck.purge_audit_logs(p_church uuid, p_before timestamptz) returns integer
language plpgsql security definer set search_path = '' as $$
declare removed integer;
begin
  if p_before > now() - interval '365 days' then
    raise exception 'audit logs are kept for at least a year';
  end if;
  delete from timecheck.audit_logs where church_id = p_church and occurred_at < p_before;
  get diagnostics removed = row_count;
  return removed;
end $$;

create or replace function timecheck.create_church(p_name text, p_timezone text default 'Asia/Manila')
returns uuid
language plpgsql as $$
declare cid uuid;
begin
  insert into timecheck.churches (name, timezone, settings)
  values (p_name, p_timezone, jsonb_build_object(
    'attendanceEditWindowDays', 7,
    'devotion', jsonb_build_object(
      'dayOpens', '00:00', 'dayCloses', '23:59', 'dayReminder', '07:00',
      'nightOpens', '18:00', 'nightCloses', '05:00', 'nightReminder', '20:00'),
    'ai', jsonb_build_object('enabled', true, 'likelyHumanBelow', 40, 'likelyAiAbove', 75, 'membersSeeOwnScore', false),
    'retention', jsonb_build_object('guestInviteDays', 90, 'deactivatedUserYears', 3, 'auditLogDays', 400),
    'ageBrackets', jsonb_build_array(12, 17, 24, 35),
    'weekOfFireWeekday', 5))
  returning id into cid;

  insert into timecheck.event_types (church_id, code, name, category, cadence, default_scope, is_system, weekday, default_start, default_end) values
    (cid, 'DEVOTION_DAY',     'Devotion (Day)',          'DAILY',            'DAILY',         'INDIVIDUAL',  true, null, null, null),
    (cid, 'DEVOTION_NIGHT',   'Devotion (Night)',        'DAILY',            'DAILY',         'INDIVIDUAL',  true, null, null, null),
    (cid, 'MORNING_PRAYER',   'Morning Prayer',          'DAILY',            'DAILY_MON_SAT', 'GROUP',       true, null, '05:00', '06:00'),
    (cid, 'WEEK_OF_FIRE',     'Week of Fire',            'WEEKLY',           'WEEKLY',        'CHURCH_WIDE', true, 5,    '19:00', '21:00'),
    (cid, 'CELL_CELEBRATION', 'Sunday Cell Celebration', 'WEEKLY',           'WEEKLY',        'CHURCH_WIDE', true, 0,    '09:00', '12:00'),
    (cid, 'CELL_MEETING',     'Cell Meeting',            'WEEKLY',           'WEEKLY',        'GROUP',       true, null, null, null),
    (cid, 'PID_ILD',          'PID/ILD',                 'LEADER_SCHEDULED', 'AD_HOC',        'GROUP',       true, null, null, null),
    (cid, 'MENTORING',        'Mentoring',               'LEADER_SCHEDULED', 'AD_HOC',        'GROUP',       true, null, null, null),
    (cid, 'PEPSOL',           'PEPSOL Training',         'ADMIN_SCHEDULED',  'SCHEDULED',     'CHURCH_WIDE', true, null, null, null),
    (cid, 'RFN_MENTORING',    'RFN Mentoring',           'ADMIN_SCHEDULED',  'SCHEDULED',     'CHURCH_WIDE', true, null, null, null),
    (cid, 'CONFERENCE',       'Conference',              'ADMIN_SCHEDULED',  'SCHEDULED',     'CHURCH_WIDE', true, null, null, null),
    (cid, 'SPECIAL_TRAINING', 'Special Training',        'ADMIN_SCHEDULED',  'SCHEDULED',     'CHURCH_WIDE', true, null, null, null),
    (cid, 'OTHER',            'Other',                   'ADMIN_SCHEDULED',  'SCHEDULED',     'CHURCH_WIDE', true, null, null, null);
  return cid;
end $$;

-- Same lockdown as public had (20261124000200_security.sql), now for this schema.
revoke all on all tables in schema timecheck from anon, authenticated;
revoke all on all sequences in schema timecheck from anon, authenticated;
revoke all on all functions in schema timecheck from anon, authenticated, public;
grant execute on function timecheck.purge_audit_logs(uuid, timestamptz) to timecheck_app;
grant execute on function timecheck.revoke_auth_sessions(uuid) to timecheck_app;
alter default privileges in schema timecheck revoke all on tables from anon, authenticated;
alter default privileges in schema timecheck revoke all on sequences from anon, authenticated;
alter default privileges in schema timecheck revoke all on functions from anon, authenticated, public;
alter default privileges in schema timecheck grant select, insert, update, delete on tables to timecheck_app;
grant usage on all sequences in schema timecheck to timecheck_app;

-- `public` now belongs to the other apps. 20261124000200 changed its default privileges for objects `postgres` creates
-- there; those survive the move, so hand back Supabase's stock defaults and stop granting TimeCheck's role anything new there.
alter default privileges in schema public revoke select, insert, update, delete on tables from timecheck_app;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;

-- ---------- Hangfire ----------
alter schema hangfire rename to timecheck_hangfire;

-- ---------- storage: one private bucket, a folder per kind ----------
-- The old devotions/avatars/exports buckets are left alone: their objects can't be moved with SQL. New files go here.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
  ('timecheck', 'timecheck', false, 52428800, array['image/jpeg','image/png','image/webp','text/csv','application/pdf',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'])
on conflict (id) do update set public = false;

-- ---------- platform: central app access (RBAC) ----------
-- Idempotent: every app's migrations carry this same block, whichever runs first creates it.
create schema if not exists platform;
revoke all on schema platform from public, anon, authenticated;

do $$
begin
  create type platform.app_role as enum ('user', 'admin', 'super_admin');
exception when duplicate_object then null;
end $$;

create table if not exists platform.apps (
  slug text primary key check (slug ~ '^[a-z][a-z0-9_]{1,30}$'),
  name text not null,
  created_at timestamptz not null default now()
);

-- One row per person per app. App 'platform' means every app (operators of the shared project).
create table if not exists platform.user_roles (
  auth_user_id uuid not null references auth.users (id) on delete cascade,
  app_slug text not null references platform.apps (slug) on delete cascade,
  role platform.app_role not null,
  granted_at timestamptz not null default now(),
  primary key (auth_user_id, app_slug)
);
create index if not exists user_roles_app_idx on platform.user_roles (app_slug);

-- RLS on, no policies: nobody but the owner reads these. Not forced, so the owner's security-definer functions below
-- (the token hook, the role sync) can, whether or not the owner has BYPASSRLS.
alter table platform.apps enable row level security;
alter table platform.user_roles enable row level security;
revoke all on all tables in schema platform from anon, authenticated;

insert into platform.apps (slug, name) values ('platform', 'All apps'), ('timecheck', 'TimeCheck') on conflict (slug) do nothing;

-- Supabase Auth calls this before issuing every access token (enable it under Authentication > Hooks), adding
-- `app_roles`, e.g. {"timecheck": "admin"}. Other apps can read it; TimeCheck still loads its roles from app_users and
-- never trusts claims beyond `sub` (ADR 0002). It never fails: a person with no rows gets {}.
create or replace function platform.custom_access_token_hook(event jsonb) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_set(event, '{claims,app_roles}', coalesce(
    (select jsonb_object_agg(r.app_slug, r.role) from platform.user_roles r where r.auth_user_id = (event ->> 'user_id')::uuid),
    '{}'::jsonb))
$$;
revoke all on function platform.custom_access_token_hook(jsonb) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'supabase_auth_admin') then
    grant usage on schema platform to supabase_auth_admin;
    grant execute on function platform.custom_access_token_hook(jsonb) to supabase_auth_admin;
  end if;
end $$;

-- TimeCheck's roles map onto the platform ones: Member and Leader are users of the app.
create or replace function timecheck.sync_platform_role(p_auth_user_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare r timecheck.user_role;
begin
  if p_auth_user_id is null then return; end if;
  -- enum order puts the highest role first; erased or deactivated rows don't count
  select u.role into r from timecheck.app_users u
  where u.auth_user_id = p_auth_user_id and u.deactivated_at is null and u.deleted_at is null
  order by u.role limit 1;
  if r is null then
    delete from platform.user_roles where auth_user_id = p_auth_user_id and app_slug = 'timecheck';
  else
    insert into platform.user_roles (auth_user_id, app_slug, role)
    values (p_auth_user_id, 'timecheck', case r when 'SUPER_ADMIN' then 'super_admin' when 'ADMIN' then 'admin' else 'user' end::platform.app_role)
    on conflict (auth_user_id, app_slug) do update set role = excluded.role;
  end if;
end $$;

create or replace function timecheck.app_users_sync_platform() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op in ('UPDATE', 'DELETE') then perform timecheck.sync_platform_role(old.auth_user_id); end if;
  if tg_op = 'INSERT' or (tg_op = 'UPDATE' and new.auth_user_id is distinct from old.auth_user_id) then
    perform timecheck.sync_platform_role(new.auth_user_id);
  end if;
  return null;
end $$;
revoke all on function timecheck.sync_platform_role(uuid), timecheck.app_users_sync_platform() from public, anon, authenticated;
-- app_users has FORCE RLS with a policy for timecheck_app only; the sync runs as the function owner, so it needs its own read policy.
create policy platform_sync on timecheck.app_users for select to current_user using (true);

create trigger app_users_sync_platform after insert or delete or update of auth_user_id, role, deactivated_at, deleted_at
  on timecheck.app_users for each row execute function timecheck.app_users_sync_platform();

do $$
declare id uuid;
begin
  for id in select distinct auth_user_id from timecheck.app_users where auth_user_id is not null loop
    perform timecheck.sync_platform_role(id);
  end loop;
end $$;

-- What TimeCheck's API needs to know about the shared identities, and nothing more.
-- An admin adding someone who already signs in to another app links that account instead of inviting a second one.
create or replace function platform.auth_user_id_by_email(p_email text) returns uuid
language sql stable security definer set search_path = '' as $$
  select id from auth.users where lower(email) = lower(trim(p_email)) limit 1
$$;
-- Erasing someone from one app must not delete the sign-in account another app still uses.
create or replace function platform.auth_user_in_other_apps(p_auth_user_id uuid, p_app text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from platform.user_roles where auth_user_id = p_auth_user_id and app_slug <> p_app)
$$;
revoke all on function platform.auth_user_id_by_email(text), platform.auth_user_in_other_apps(uuid, text) from public, anon, authenticated;
grant usage on schema platform to timecheck_app;
grant execute on function platform.auth_user_id_by_email(text), platform.auth_user_in_other_apps(uuid, text) to timecheck_app;
