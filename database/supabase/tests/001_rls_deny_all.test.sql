begin;
create extension if not exists pgtap with schema extensions;
select plan(8);

select is_empty('select * from timecheck.tables_without_rls()', 'every timecheck and platform table has RLS enabled');

-- anon / authenticated cannot read or write anything (seed data exists, so a visible row would be a leak)
set local role anon;
select throws_ok('select count(*) from timecheck.app_users', '42501', null, 'anon cannot read app_users');
select throws_ok('select count(*) from timecheck.devotions', '42501', null, 'anon cannot read devotions');
select throws_ok($$insert into timecheck.audit_logs(action) values ('x')$$, '42501', null, 'anon cannot write audit_logs');
reset role;

set local role authenticated;
select throws_ok('select count(*) from timecheck.app_users', '42501', null, 'authenticated cannot read app_users');
select throws_ok('select count(*) from timecheck.attendance', '42501', null, 'authenticated cannot read attendance');
select throws_ok('select timecheck.create_church(''x'')', '42501', null, 'authenticated cannot call create_church');
reset role;

select is(
  (select count(*)::int from storage.buckets where id in ('timecheck','devotions','avatars','exports') and public),
  0, 'storage buckets are private');

select * from finish();
rollback;
