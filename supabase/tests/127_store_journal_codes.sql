-- A store keeps its QuickBooks code (0168).
begin;
\ir helpers/setup.psql

select plan(9);

create function tests.code(p_name text) returns text language sql as $$
  select journal_code from locations where name = p_name;
$$;
grant execute on all functions in schema tests to authenticated;

select is(tests.code('Main store'), 'MAINSTORE', 'the first store''s code comes from its name');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into locations (name) values ('Eastside');
select is(tests.code('Eastside'), 'EASTSIDE', 'a new store gets one');
update locations set name = 'Riverside' where name = 'Eastside';
select is(tests.code('Riverside'), 'EASTSIDE', 'it stays when the store is renamed');
insert into locations (name) values ('East Side');
select matches(tests.code('East Side'), '^EASTS[0-9A-F]{4}$', 'another that would read the same is told apart by its id');
select is(tests.code('Riverside'), 'EASTSIDE', 'and the first keeps its code');
insert into locations (name) values ('東京');
select matches(tests.code('東京'), '^[0-9A-F]{4}$', 'a name with no plain letters uses the id');
select throws_ok($$ update locations set journal_code = 'X' where name = 'Riverside' $$, '42501', null, 'an admin can''t change a code');
select throws_ok($$ insert into locations (name, journal_code) values ('North', 'X') $$, '42501', null, 'nor choose one');
select ok((select max(length(journal_code)) <= 9 from locations), 'every code fits QuickBooks'' limit');

select * from finish();
rollback;
