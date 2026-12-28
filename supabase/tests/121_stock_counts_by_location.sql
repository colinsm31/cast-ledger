-- Counting each store's stock (0162).
begin;
\ir helpers/setup.psql

select plan(25);

create function tests.eastside() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000f2'::uuid $$;
create table tests.ids (name text primary key, id uuid);
grant usage on schema tests to authenticated;
grant all on tests.ids to authenticated;
create function tests.id(p_name text) returns uuid language sql as $$ select id from tests.ids where name = p_name $$;
create function tests.unit(p_barcode text) returns uuid language sql as $$
  select id from public.product_units where barcode = p_barcode
$$;
create function tests.frames(p_count text) returns text language sql as $$
  select string_agg(barcode || ' ' || outcome, ', ' order by barcode) from public.stock_count_frames
   where stock_count_id = tests.id(p_count)
$$;
create function tests.where_is(p_barcode text) returns text language sql as $$
  select u.status || ' at ' || l.name from public.product_units u join public.locations l on l.id = u.location_id
   where u.barcode = p_barcode
$$;
create function tests.strings(p_store uuid) returns numeric language sql as $$
  select trim_scale(on_hand) from public.location_stock
   where product_id = '00000000-0000-0000-0000-0000000000b1' and location_id = p_store
$$;
grant execute on all functions in schema tests to authenticated;

-- Main has 10 strings and frames M-1, M-2. Eastside has 3 strings and frames
-- E-1, E-2. T-1 is on its way from Main to Eastside.
select tests.add_eastside();
insert into inventory_txns (txn_type, product_id, qty, location_id)
values ('receive', '00000000-0000-0000-0000-0000000000b1', 3, tests.eastside());
insert into product_units (product_id, barcode, status, location_id) values
  ('00000000-0000-0000-0000-0000000000b2', 'M-1', 'in_stock', tests.main_store()),
  ('00000000-0000-0000-0000-0000000000b2', 'M-2', 'in_stock', tests.main_store()),
  ('00000000-0000-0000-0000-0000000000b2', 'E-1', 'in_stock', tests.eastside()),
  ('00000000-0000-0000-0000-0000000000b2', 'E-2', 'in_stock', tests.eastside()),
  ('00000000-0000-0000-0000-0000000000b2', 'T-1', 'in_stock', tests.main_store());
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
insert into tests.ids values ('transfer', save_stock_transfer(null, tests.eastside(), '[]', jsonb_build_array(tests.unit('T-1'))));
select send_stock_transfer(tests.id('transfer'));

-- One open count per store ----------------------------------------------------------------------
insert into tests.ids values ('main', start_stock_count(null, null, null));
select tests.at_store(tests.eastside());
insert into tests.ids values ('east', start_stock_count(null, null, null));
select is((select array_agg(l.name order by l.name) from stock_counts c join locations l on l.id = c.location_id
            where c.status = 'open'), array['Eastside', 'Main store']::text[], 'each store has its own count open');
select throws_like($$ select start_stock_count(null, null, null) $$, 'SC-% is still open%',
                   'but only one per store');

-- Counting into another store's count -----------------------------------------------------------
select throws_like($$ select count_stock_scan(tests.id('main'), 'M-1') $$,
                   'SC-% is counting Main store; switch to that store to count in it',
                   'Eastside can''t scan into Main''s count');
select throws_like($$ select set_stock_count_qty(tests.id('main'), '00000000-0000-0000-0000-0000000000b1', 1) $$,
                   'SC-% is counting Main store%', 'or type a quantity into it');
select throws_like($$ select set_stock_count_unit_seen(tests.id('main'), tests.unit('M-1'), true) $$,
                   'SC-% is counting Main store%', 'or tick a frame in it');

-- Eastside counts: E-2 is there, E-1 isn't; 3 strings expected, 2 counted.
select count_stock_scan(tests.id('east'), 'E-2');
select set_stock_count_qty(tests.id('east'), '00000000-0000-0000-0000-0000000000b1', 2);
-- Main counts: M-1, plus E-1 (recorded at Eastside) and T-1 (still on its way); 10 strings expected, 7 counted.
select tests.at_store(tests.main_store());
select count_stock_scan(tests.id('main'), code) from unnest(array['M-1', 'E-1', 'T-1']) code;
select is((count_stock_scan(tests.id('main'), 'E-1') ->> 'already_seen')::boolean, true, 'a frame from another store can be scanned');
select set_stock_count_qty(tests.id('main'), '00000000-0000-0000-0000-0000000000b1', 7);

-- What each count expects ----------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is(tests.frames('main'), 'E-1 other_store, M-1 found, M-2 missing, T-1 in_transit',
          'Main expects its own frames; E-1 is at another store; T-1 is on the way');
select is(tests.frames('east'), 'E-1 missing, E-2 found', 'Eastside expects only its own frames');
select is((select trim_scale(expected_qty) || ' expected, ' || trim_scale(counted_qty) || ' counted'
             from stock_count_review(tests.id('east')) where product_id = '00000000-0000-0000-0000-0000000000b1'),
          '3 expected, 2 counted', 'Eastside expects its own strings, not the shop''s');
select is((select trim_scale(expected_qty) || ' expected, ' || trim_scale(counted_qty) || ' counted'
             from stock_count_review(tests.id('main')) where product_id = '00000000-0000-0000-0000-0000000000b1'),
          '10 expected, 7 counted', 'and Main its own');
select is((select trim_scale(expected_qty) || ' expected, ' || trim_scale(counted_qty) || ' counted'
             from stock_count_review(tests.id('main')) where product_id = '00000000-0000-0000-0000-0000000000b2'),
          '2 expected, 2 counted', 'Main counts M-1 and E-1, not T-1, against M-1 and M-2');

-- Eastside posts first, from Main's register ------------------------------------------------------
select is(post_stock_count(tests.id('east'), null, null) ->> 'frames_retired', '1', 'an admin posts Eastside''s count from any register');
select is(tests.where_is('E-1'), 'retired at Eastside', 'Eastside''s post retires E-1');
select is((select location_id from inventory_txns where stock_count_id = tests.id('east')), tests.eastside(),
          'its string adjustment is at Eastside');
select is(tests.strings(tests.eastside()) || ' and ' || tests.strings(tests.main_store()), '2 and 10',
          'Eastside has what it counted; Main is untouched');

-- Then Main posts: E-1 was found there.
select is(tests.frames('main'), 'E-1 back_in_stock, M-1 found, M-2 missing, T-1 in_transit',
          'E-1, retired by Eastside''s count, is back in stock for Main''s');
select is(post_stock_count(tests.id('main'), null, null) - 'adjusted' - 'units_up' - 'units_down',
          '{"frames_back": 1, "frames_moved": 0, "frames_retired": 1}'::jsonb, 'Main''s post brings E-1 back and retires M-2');
select is(tests.where_is('E-1') || ', ' || tests.where_is('M-2') || ', ' || tests.where_is('T-1'),
          'in_stock at Main store, retired at Main store, in_transit at Main store',
          'E-1 is in stock at Main; T-1 is left on its way');
select is(tests.strings(tests.main_store()), 7::numeric, 'Main has the 7 strings it counted');

-- A frame found at the wrong store moves there ------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
insert into tests.ids values ('again', start_stock_count(array['00000000-0000-0000-0000-0000000000d2'::uuid], null, null));
select count_stock_scan(tests.id('again'), code) from unnest(array['M-1', 'E-1', 'E-2']) code;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is(post_stock_count(tests.id('again'), null, null) ->> 'frames_moved', '1', 'posting moves E-2 to Main');
select is(tests.where_is('E-2'), 'in_stock at Main store', 'E-2 is in stock at Main');
select is((select string_agg(reason, '; ') from unit_status_changes
            where product_unit_id = tests.unit('E-2') and stock_count_id = tests.id('again')),
          'Moved from Eastside to Main store', 'its history says where it moved from, and which count did it');

-- A transfer received during a count is new to it ----------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.eastside());
insert into tests.ids values ('arriving', start_stock_count(array['00000000-0000-0000-0000-0000000000d2'::uuid], null, null));
select tests.clear_authentication();
update stock_counts set started_at = now() - interval '30 minutes' where id = tests.id('arriving');
update product_units set created_at = now() - interval '1 hour' where barcode = 'T-1';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.eastside());
select receive_stock_transfer(tests.id('transfer'), '[]', jsonb_build_array(tests.unit('T-1')));
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is(tests.frames('arriving'), 'T-1 new', 'T-1, received after the count began, is new to it');
select is(post_stock_count(tests.id('arriving'), null, null) ->> 'frames_retired', '0', 'so posting leaves it alone');

-- What was on hand is worked out per store only inside the database ------------------------------------
select is(has_function_privilege('authenticated', 'stock_on_hand_at(uuid, timestamptz, uuid)', 'execute'), false,
          'staff can''t work out what a store had directly');

select * from finish();
rollback;
