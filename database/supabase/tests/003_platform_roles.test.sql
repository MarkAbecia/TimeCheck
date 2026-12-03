-- Central app access (ADR 0010): TimeCheck roles keep platform.user_roles in step, the token hook reports them, and the
-- Data API roles can't see or call any of it.
begin;
create extension if not exists pgtap with schema extensions;
select plan(7);

create temp view admin_platform_role as
  select r.role::text from platform.user_roles r join timecheck.app_users u on u.auth_user_id = r.auth_user_id
  where u.email = 'admin@timecheck.test' and r.app_slug = 'timecheck';

select is((select role from admin_platform_role), 'admin', 'a seeded Admin is a timecheck admin');

update timecheck.app_users set role = 'LEADER' where email = 'admin@timecheck.test';
select is((select role from admin_platform_role), 'user', 'a Leader is a timecheck user');

update timecheck.app_users set deactivated_at = now() where email = 'admin@timecheck.test';
select is_empty('select * from admin_platform_role', 'a deactivated person loses access to the app');

select is(
  platform.custom_access_token_hook(jsonb_build_object(
    'user_id', (select auth_user_id from timecheck.app_users where email = 'super@timecheck.test'),
    'claims', jsonb_build_object('sub', 'x'))) #>> '{claims,app_roles,timecheck}',
  'super_admin', 'the token hook adds app_roles');
select is(
  platform.custom_access_token_hook('{"user_id":"00000000-0000-0000-0000-000000000000","claims":{"sub":"y"}}') -> 'claims' -> 'app_roles',
  '{}'::jsonb, 'someone with no app gets an empty app_roles, not an error');

set local role authenticated;
select throws_ok('select count(*) from platform.user_roles', '42501', null, 'authenticated cannot read platform roles');
select throws_ok($$select platform.auth_user_id_by_email('super@timecheck.test')$$, '42501', null, 'authenticated cannot look up accounts');
reset role;

select * from finish();
rollback;
