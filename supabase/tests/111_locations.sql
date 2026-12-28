-- The shop's stores, and which one a request comes from (0152).
begin;
\ir helpers/setup.psql

select plan(22);

-- One store to start ------------------------------------------------------------------
select results_eq($$ select name, is_active, address, tax_rate from locations $$,
                  $$ values ('Main store', true, null::text, null::numeric) $$, 'a shop starts with one store');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select is(current_location_id(), tests.main_store(), 'with one store, a request with no header is from it');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select is(requested_location_id(), null::uuid, 'a store that doesn''t exist is ignored');
select is(current_location_id(), tests.main_store(), '…and the only store is used');
select set_config('request.headers', '{"x-acestock-location":"not-a-uuid"}', true);
select is(current_location_id(), tests.main_store(), 'a header that isn''t an id is ignored');
select set_config('request.headers', '', true);
select is(current_location_id(), tests.main_store(), 'no headers at all is fine');

-- Who can read and write ------------------------------------------------------------------
select is((select count(*)::int from locations), 1, 'staff see the stores');
select throws_ok($$ insert into locations (name) values ('Sneaky') $$, '42501', null, 'staff can''t add a store');
update locations set name = 'Mine';
select is((select name from locations), 'Main store', 'staff can''t rename one (0165: admins can)');
select tests.clear_authentication();
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ insert into locations (name, is_active) values ('Closed', false) $$, '42501', null,
                 'an admin adds a store open, not closed (0165)');
select tests.clear_authentication();
select tests.act_as_anon();
select throws_ok($$ select * from locations $$, '42501', null, 'signed-out visitors see none');
select tests.clear_authentication();

-- Two stores ----------------------------------------------------------------------------------
select tests.add_eastside();
select throws_ok($$ insert into locations (name) values (' EASTSIDE ') $$, '23505', null, 'store names are unique');
select throws_ok($$ insert into locations (name) values ('  ') $$, '23514', null, 'a store needs a name');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select current_location_id() $$, '22023', 'Choose which store this register is in first',
                 'with two stores and no header, it refuses to guess');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select is(current_location_id(), '00000000-0000-0000-0000-0000000000f2'::uuid, 'the named store is used');
select tests.clear_authentication();
update locations set is_active = false where name = 'Eastside';
select is(requested_location_id(), null::uuid, 'a closed store isn''t used');
select is(current_location_id(), tests.main_store(), '…the only one in use is');

-- Tax and address fall back to the shop's --------------------------------------------------------
update settings set shop_address = '1 Main St' where id;
select is(location_tax_rate('00000000-0000-0000-0000-0000000000f2'), 8.25, 'a store with no rate uses the shop''s');
select is(location_address('00000000-0000-0000-0000-0000000000f2'), '1 Main St', '…and the shop''s address');
update locations set tax_rate = 0, address = '2 East St' where name = 'Eastside';
select is(location_tax_rate('00000000-0000-0000-0000-0000000000f2'), 0::numeric, 'a store''s own rate wins, even 0');
select is(location_address('00000000-0000-0000-0000-0000000000f2'), '2 East St', '…and its own address');
select throws_ok($$ update locations set tax_rate = 'NaN' where name = 'Eastside' $$, '23514', null,
                 'a rate must be a number from 0 to 100');

select * from finish();
rollback;
