-- Receiving and finishing transfers (0160).
begin;
\ir helpers/setup.psql

select plan(30);

create function tests.unit(p_barcode text) returns uuid language sql as $$
  select id from public.product_units where barcode = p_barcode
$$;
create function tests.on_hand(p_store uuid) returns numeric language sql as $$
  select trim_scale(on_hand) from public.location_stock
   where product_id = '00000000-0000-0000-0000-0000000000b1' and location_id = p_store
$$;
create function tests.eastside() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000f2'::uuid $$;
create table tests.ids (name text primary key, id uuid);
grant usage on schema tests to authenticated;
grant all on tests.ids to authenticated;
grant execute on all functions in schema tests to authenticated;
create function tests.id(p_name text) returns uuid language sql as $$ select id from tests.ids where name = p_name $$;
create function tests.tr(p_name text) returns text language sql as $$
  select public.stock_transfer_label(number) from public.stock_transfers where id = tests.id(p_name)
$$;
grant execute on all functions in schema tests to authenticated;

select tests.add_eastside();
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
select receive_units('00000000-0000-0000-0000-0000000000b2', '["RQ-1", "RQ-2", "RQ-3", "RQ-4"]');
select set_unit_status(tests.unit('RQ-2'), 'demo', null);
insert into tests.ids values ('one', save_stock_transfer(null, tests.eastside(),
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":4}]', jsonb_build_array(tests.unit('RQ-1'), tests.unit('RQ-2'))));
select send_stock_transfer(tests.id('one'));

-- On the way -------------------------------------------------------------------------------------
select is((select array_agg(trim_scale(qty) order by product_id) from stock_on_the_way where location_id = tests.eastside()),
          array[4, 2]::numeric[], 'Eastside is waiting for 4 strings and 2 frames');
select is((select count(*) from stock_on_the_way where location_id = tests.main_store()), 0::bigint, 'Main is waiting for nothing');

-- Only the destination receives ---------------------------------------------------------------------
select throws_ok($$ select receive_stock_transfer(tests.id('one'), '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]', '[]') $$,
                 '22023', tests.tr('one') || ' is going to Eastside: receive it there', 'Main can''t receive it');
select tests.at_store(tests.eastside());
select throws_ok($$ select receive_stock_transfer(tests.id('one'), '[]', '[]') $$, '22023', 'Choose what arrived', 'something arrived');
select throws_ok($$ select receive_stock_transfer(tests.id('one'), '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":5}]', '[]') $$,
                 '22023', 'Only 4 of TestBrand Test String 16 are still on the way', 'no more than was sent');
select throws_ok($$ select receive_stock_transfer(tests.id('one'), '[{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":1}]', '[]') $$,
                 '22023', 'That product isn''t on ' || tests.tr('one'), 'only what''s on it');
select throws_ok($$ select receive_stock_transfer(tests.id('one'), '[]', jsonb_build_array(tests.unit('RQ-3'))) $$,
                 '22023', 'That frame isn''t on ' || tests.tr('one'), 'only frames on it');

-- A box at a time -------------------------------------------------------------------------------------
select is(receive_stock_transfer(tests.id('one'), '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1.5}]',
          jsonb_build_array(tests.unit('RQ-2'))), false, 'part of it arrives');
select is(tests.on_hand(tests.eastside()), 1.5, 'the strings that came are at Eastside');
select is((select trim_scale(qty) || ' at ' || unit_cost || ': ' || note from inventory_txns
            where stock_transfer_id = tests.id('one') and qty > 0),
          '1.5 at 8.00: Received from Main store on ' || tests.tr('one'), 'at the cost they were sent at');
select is((select status || ' at ' || (location_id = tests.eastside()) from product_units where barcode = 'RQ-2'),
          'demo at true', 'a demo frame is a demo again, at Eastside');
select is((select reason from unit_status_changes where product_unit_id = tests.unit('RQ-2') and from_status = 'in_transit'),
          'Received from Main store on ' || tests.tr('one'), 'its history says where from');
select is((select status from stock_transfers where id = tests.id('one')), 'sent', 'the rest is still on the way');
select throws_ok($$ select receive_stock_transfer(tests.id('one'), '[]', jsonb_build_array(tests.unit('RQ-2'))) $$,
                 '22023', 'Frame RQ-2 has already been received', 'a frame arrives once');
select is(receive_stock_transfer(tests.id('one'), '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":2.5}]',
          jsonb_build_array(tests.unit('RQ-1'))), true, 'the rest arrives');
select is((select status || ' ' || (received_by = '00000000-0000-0000-0000-0000000000a1') from stock_transfers where id = tests.id('one')),
          'received true', 'and the transfer is received');
select is((select status from product_units where barcode = 'RQ-1'), 'in_stock', 'a stock frame is in stock again');
select is(tests.on_hand(tests.eastside()), 4::numeric, 'all four strings are at Eastside');
select is(tests.on_hand(tests.main_store()), 6::numeric, 'and gone from Main');
select throws_ok($$ select receive_stock_transfer(tests.id('one'), '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]', '[]') $$,
                 '22023', tests.tr('one') || ' is received, not on the way', 'a received transfer is done');

-- Finishing what won't arrive -----------------------------------------------------------------------------
select tests.at_store(tests.main_store());
insert into tests.ids values ('two', save_stock_transfer(null, tests.eastside(),
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":5}]', jsonb_build_array(tests.unit('RQ-3'), tests.unit('RQ-4'))));
select send_stock_transfer(tests.id('two'));
select tests.at_store(tests.eastside());
select receive_stock_transfer(tests.id('two'), '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":2}]', '[]');
select throws_ok($$ select finish_stock_transfer(tests.id('two'), '[]', '[]') $$, '42501', null, 'only an admin finishes one');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select finish_stock_transfer(tests.id('two'), '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":4}]', '[]') $$,
                 '22023', 'Enter up to 3 of TestBrand Test String 16 as returned', 'no more returned than is on the way');
select lives_ok($$ select finish_stock_transfer(tests.id('two'), '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]',
                   jsonb_build_array(tests.unit('RQ-3'))) $$, 'one string and a frame came back; the rest is lost');
select is((select qty_received || '/' || qty_returned || '/' || qty_lost from stock_transfer_lines where stock_transfer_id = tests.id('two')),
          '2.000/1.000/2.000', 'the line says what became of each');
select is(tests.on_hand(tests.main_store()), 2::numeric, 'Main has the returned string back (6 − 5 + 1)');
select is((select trim_scale(sum(qty)) from inventory_txns where stock_transfer_id = tests.id('two') and txn_type = 'adjust'
            and note = 'Lost in transfer ' || tests.tr('two') and location_id = tests.main_store()),
          -2::numeric, 'the lost strings are written off at Main');
select is((select array_agg(status || '@' || (location_id = tests.main_store()) order by barcode) from product_units
            where barcode in ('RQ-3', 'RQ-4')), array['in_stock@true', 'retired@true'], 'the returned frame is back, the lost one retired');
select is((select reason from unit_status_changes where product_unit_id = tests.unit('RQ-4') and to_status = 'retired'),
          'Lost in transfer ' || tests.tr('two'), 'the lost frame''s history says so');
select is((select status from stock_transfers where id = tests.id('two')), 'received', 'the transfer is settled');
select is((select count(*) from stock_on_the_way), 0::bigint, 'nothing is on the way');

select * from finish();
rollback;
