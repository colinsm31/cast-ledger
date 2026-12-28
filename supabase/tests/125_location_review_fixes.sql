-- Review fixes for several stores, part B (0166).
begin;
\ir helpers/setup.psql

select plan(18);

create function tests.eastside() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000f2'::uuid $$;
create function tests.today() returns date language sql as $$ select (now() at time zone 'America/Chicago')::date $$;
create function tests.strings() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000b1'::uuid $$;
grant execute on all functions in schema tests to authenticated;
update settings set time_zone = 'America/Chicago' where id;
select tests.add_eastside();
insert into drawers (id, name, location_id) values ('00000000-0000-0000-0000-0000000000d2', 'East drawer', tests.eastside());

-- Every store together is worth the stores added up --------------------------------------------------
delete from inventory_txns where product_id = tests.strings();
insert into inventory_txns (txn_type, product_id, qty, location_id) values
  ('adjust', tests.strings(), -1, tests.main_store()), ('receive', tests.strings(), 5, tests.eastside());
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select on_hand::numeric, value_at_cost = 5 * cost, retail_value = 5 * sell_price
       from report_inventory_value() where product_id = tests.strings() $$,
  $$ values (4::numeric, true, true) $$, 'Main at -1 takes nothing off the value of Eastside''s 5');
select is(
  (select sum(value_at_cost) from report_inventory_value() where product_id = tests.strings()),
  (select sum(value_at_cost) from (select * from report_inventory_value(tests.main_store())
                                   union all select * from report_inventory_value(tests.eastside())) s
    where product_id = tests.strings()),
  'the same as the two stores'' reports added up');
select tests.clear_authentication();
insert into inventory_txns (txn_type, product_id, qty, location_id) values ('adjust', tests.strings(), -4, tests.main_store());
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select on_hand::numeric, value_at_cost = 5 * cost from report_inventory_value() where product_id = tests.strings() $$,
  $$ values (0::numeric, true) $$, 'still listed when the stores cancel out');
select tests.clear_authentication();
insert into inventory_txns (txn_type, product_id, qty, location_id) values ('adjust', tests.strings(), -4, tests.eastside());

-- A store that never used End of Day has no days to close ---------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.eastside());
select record_sale(jsonb_build_array(jsonb_build_object('product_id', tests.strings(), 'qty', 1, 'unit_price', 20)),
                   null, '[{"method":"credit","amount":21.65}]', 'east');
select is_empty($$ select * from open_days_at(tests.eastside()) $$, 'sales, but End of Day never used: nothing to close');
select results_eq($$ select * from unclosed_days() $$, $$ values (tests.today()) $$, 'End of Day still offers today');

-- Once it has, today must be closed before the store is -----------------------------------------------
select close_drawer(open_drawer('00000000-0000-0000-0000-0000000000d2', '{"20": 5}'), '{"20": 5}', null);
select results_eq($$ select * from open_days_at(tests.eastside()) $$, $$ values (tests.today()) $$, 'its day is still to close');
select is_empty($$ select * from open_days_at(tests.main_store()) $$, 'Main''s days are its own');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select set_location_active(tests.eastside(), false) $$, '22023',
                 'Eastside can''t close yet: 1 day to close in End of Day. Move, finish or cancel them first',
                 'Eastside can''t close with its day open');
select close_day(tests.today());
select is_empty($$ select * from open_days_at(tests.eastside()) $$, 'closed: nothing left to close');
select is_empty($$ select * from unclosed_days() $$, 'nor for its register');
select reopen_day(tests.today(), null);
select results_eq($$ select * from open_days_at(tests.eastside()) $$, $$ values (tests.today()) $$, 'reopened: to close again');
select close_day(tests.today());

-- A retired frame stays out of a closed store ----------------------------------------------------------
select receive_units('00000000-0000-0000-0000-0000000000b2', '["EASTR"]');
select set_unit_status((select id from product_units where barcode = 'EASTR'), 'retired', null);
select lives_ok($$ select set_unit_status((select id from product_units where barcode = 'EASTR'), 'in_stock', null) $$,
                'back in stock while the store is open');
select set_unit_status((select id from product_units where barcode = 'EASTR'), 'retired', null);
select lives_ok($$ select set_location_active(tests.eastside(), false) $$, 'with the day closed, Eastside closes');
select throws_ok($$ select set_unit_status((select id from product_units where barcode = 'EASTR'), 'in_stock', null) $$, '22023',
                 'Eastside is closed, so this frame can''t go back in stock there', 'not into stock at a closed store');
select throws_ok($$ select set_unit_status((select id from product_units where barcode = 'EASTR'), 'demo', null) $$, '22023',
                 'Eastside is closed, so this frame can''t go back in stock there', 'nor its demo rack');
select is((select status from product_units where barcode = 'EASTR'), 'retired', 'it stays retired');

-- Who may ask -------------------------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a3');
select throws_ok($$ select * from open_days_at(tests.main_store()) $$, '42501', null, 'staff only');
select tests.clear_authentication();
select ok(not has_function_privilege('authenticated', 'location_close_blockers(uuid)', 'execute'), 'what is left stays internal');

select * from finish();
rollback;
