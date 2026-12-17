-- Fixes from the 6D part A code review (0157).
begin;
\ir helpers/setup.psql

select plan(11);

select tests.add_eastside();
update settings set time_zone = 'America/Chicago' where id;
create function tests.today() returns date language sql as $$ select (now() at time zone 'America/Chicago')::date $$;
create function tests.eastside_drawer() returns uuid language sql as $$
  select id from public.drawers where location_id = '00000000-0000-0000-0000-0000000000f2'
$$;
grant execute on all functions in schema tests to authenticated;

-- A register uses only its own store's drawers ------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
insert into drawers (name) values ('East drawer');
select tests.at_store(tests.main_store());
select throws_ok($$ select open_drawer(tests.eastside_drawer(), '{"20": 5}') $$, '22023',
                 'That drawer is at Eastside: use it on a register there', 'another store''s drawer can''t be opened');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select lives_ok($$ select open_drawer(tests.eastside_drawer(), '{"20": 5}') $$, 'its own store opens it');
create temp table east_session as select id from drawer_sessions where closed_at is null and drawer_id = tests.eastside_drawer();
grant select on east_session to authenticated;

select tests.at_store(tests.main_store());
select throws_ok($$ select record_drawer_movement((select id from east_session), 'paid_out', 5, null) $$, '22023',
                 'That drawer is at Eastside: use it on a register there', 'nor paid in or out of');
select throws_ok($$ select close_drawer((select id from east_session), '{"20": 5}', null) $$, '22023',
                 'That drawer is at Eastside: use it on a register there', 'nor counted and closed');
select is((select closed_at from drawer_sessions where id = (select id from east_session)), null, 'it stays open');

select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select lives_ok($$ select record_drawer_movement((select id from east_session), 'paid_out', 5, null) $$, 'Eastside pays out of it');
select lives_ok($$ select close_drawer((select id from east_session), '{"20": 4, "5": 1}', null) $$, 'and closes it');

-- Every store together is for admins ------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select report_day(tests.today(), null) $$, '42501', null,
                 'staff can''t see every store together');
select lives_ok($$ select report_day(tests.today(), tests.main_store()) $$, 'but can see a store');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$ select report_day(tests.today(), null) $$, 'admins can');

-- With one store in use, every store is that store, so staff can still ask for it.
select tests.clear_authentication();
update locations set is_active = false where id = '00000000-0000-0000-0000-0000000000f2';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select lives_ok($$ select report_day(tests.today(), null) $$, 'with one store staff still can');

select * from finish();
rollback;
