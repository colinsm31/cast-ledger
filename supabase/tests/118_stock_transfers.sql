-- Sending stock to another store (0159).
begin;
\ir helpers/setup.psql

select plan(31);

create function tests.unit(p_barcode text) returns uuid language sql as $$
  select id from public.product_units where barcode = p_barcode
$$;
create function tests.on_hand(p_store uuid) returns numeric language sql as $$
  select trim_scale(on_hand) from public.location_stock
   where product_id = '00000000-0000-0000-0000-0000000000b1' and location_id = p_store
$$;
grant execute on all functions in schema tests to authenticated;

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
select receive_units('00000000-0000-0000-0000-0000000000b2', '["RQ-1", "RQ-2", "RQ-3"]');
select set_unit_status(tests.unit('RQ-2'), 'demo', null);

-- With one store there's nowhere to send to ------------------------------------------------------
select throws_ok($$ select save_stock_transfer(null, tests.main_store(), '[]', '[]') $$, '22023',
                 'Choose another store: this is where it''s being sent from', 'one store: nowhere to send to');
select throws_ok($$ insert into stock_transfers (to_location_id) values (tests.main_store()) $$, '42501', null,
                 'transfers are written only through the functions');

select tests.clear_authentication();
select tests.add_eastside();
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());

-- A draft ---------------------------------------------------------------------------------------------
select throws_ok($$ select save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2',
                   '[{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":1}]', '[]') $$, '22023',
                 'TestBrand Test Racquet 100 is tracked by frame: add the frames themselves', 'frames go by frame, not count');
select throws_ok($$ select save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2',
                   '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1},{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":2}]', '[]') $$,
                 '22023', 'TestBrand Test String 16 is on the list twice', 'a product once per transfer');
select throws_ok($$ select save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2',
                   '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":0}]', '[]') $$,
                 '22023', null, 'a quantity over zero');
create temp table t as
  select save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2',
           '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":3}]',
           jsonb_build_array(tests.unit('RQ-1'), tests.unit('RQ-2')), ' For the weekend ') as id;
grant select on t to authenticated;
select tests.clear_authentication();
create function tests.tr() returns text language sql as $$
  select public.stock_transfer_label(number) from public.stock_transfers where id = (select id from t)
$$;
grant execute on function tests.tr() to authenticated;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select ok((select number >= 1001 and status || ' ' || note = 'draft For the weekend' from stock_transfers where id = (select id from t)),
          'a draft, numbered from TR-1001, with its note trimmed');
select is((select from_location_id from stock_transfers where id = (select id from t)), tests.main_store(),
          'from this register''s store');
select is(tests.on_hand(tests.main_store()), 10::numeric, 'a draft takes nothing yet');

select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select throws_ok($$ select send_stock_transfer((select id from t)) $$, '22023',
                 tests.tr() || ' is being sent from Main store: change it there', 'only the sending store sends it');
select throws_ok($$ select save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2', '[]',
                   jsonb_build_array(tests.unit('RQ-3'))) $$, '22023', 'Choose another store: this is where it''s being sent from',
                 'a store can''t send to itself');
select throws_ok($$ select save_stock_transfer(null, tests.main_store(), '[]', jsonb_build_array(tests.unit('RQ-3'))) $$,
                 '22023', 'Frame RQ-3 is at Main store, not here', 'only frames that are here');

-- Sending ---------------------------------------------------------------------------------------------
select tests.at_store(tests.main_store());
select lives_ok($$ select send_stock_transfer((select id from t)) $$, 'Main sends it');
select is(tests.on_hand(tests.main_store()), 7::numeric, 'the strings leave Main');
select is(tests.on_hand('00000000-0000-0000-0000-0000000000f2'), 0::numeric, 'and aren''t at Eastside yet');
select is((select trim_scale(-qty) || ' at ' || unit_cost || ': ' || note from inventory_txns
            where stock_transfer_id = (select id from t)),
          '3 at 8.00: Sent to Eastside on ' || tests.tr(), 'one "transfer" row at the cost when sent');
select is((select unit_cost from stock_transfer_lines where stock_transfer_id = (select id from t)), 8.00::numeric,
          'the line keeps that cost');
select is((select array_agg(status order by barcode) from product_units where barcode in ('RQ-1', 'RQ-2')),
          array['in_transit', 'in_transit'], 'the frames are on the way');
select is((select array_agg(status_before order by status_before) from stock_transfer_units where stock_transfer_id = (select id from t)),
          array['demo', 'in_stock'], 'each remembers what it was');
select is((select reason || ' / ' || (stock_transfer_id = (select id from t)) from unit_status_changes
            where product_unit_id = tests.unit('RQ-1') and to_status = 'in_transit'),
          'Sent to Eastside on ' || tests.tr() || ' / true', 'frame history names the transfer');
select is((select status || ' ' || (sent_by = '00000000-0000-0000-0000-0000000000a1') from stock_transfers where id = (select id from t)),
          'sent true', 'the transfer is sent, by whom');
select throws_ok($$ select send_stock_transfer((select id from t)) $$, '22023', tests.tr() || ' has already been sent', 'sent once');
select throws_ok($$ select cancel_stock_transfer((select id from t)) $$, '22023', tests.tr() || ' has already been sent',
                 'a sent transfer isn''t cancelled');

-- On the way, a frame can't be sold, retired or sent again -------------------------------------------
select throws_ok($$ select set_unit_status(tests.unit('RQ-1'), 'retired', null) $$, 'P0001',
                 'This frame is in_transit, so it can''t be moved here', 'or retired');
select throws_ok($$ select send_stock_transfer(save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2', '[]',
                   jsonb_build_array(tests.unit('RQ-1')))) $$, '22023', 'Frame RQ-1 is already on the way somewhere, so it can''t be sent',
                 'or sent twice');

-- Overselling --------------------------------------------------------------------------------------------
select tests.clear_authentication();
update settings set block_oversell = true where id;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
select throws_ok($$ select send_stock_transfer(save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2',
                   '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":8}]', '[]')) $$, '22023',
                 'Only 7 of TestBrand Test String 16 on hand here', 'with overselling blocked, no more than is here');
select tests.clear_authentication();
update settings set block_oversell = false where id;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
select lives_ok($$ select send_stock_transfer(save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2',
                   '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":8}]', '[]')) $$,
                'with it allowed, it goes (the screen warns)');

-- Cancelling and empty drafts ------------------------------------------------------------------------------
create temp table d as select save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2', '[]', '[]') as id;
grant select on d to authenticated;
select throws_ok($$ select send_stock_transfer((select id from d)) $$, '22023', 'Add something to send first', 'nothing to send');
select lives_ok($$ select cancel_stock_transfer((select id from d)) $$, 'a draft can be cancelled');
select is((select status from stock_transfers where id = (select id from d)), 'cancelled', 'and is');

-- A frame that changes stores says so (6D review) ----------------------------------------------------------
select tests.clear_authentication();
update product_units set location_id = '00000000-0000-0000-0000-0000000000f2' where barcode = 'RQ-3';
select is((select reason from unit_status_changes where product_unit_id = tests.unit('RQ-3') and from_status is not null),
          'Moved from Main store to Eastside', 'a move between stores says where');

-- An account waiting for approval can't use any of it ------------------------------------------------------
select tests.create_staff('00000000-0000-0000-0000-0000000000a3', 'pending@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a3');
select throws_ok($$ select save_stock_transfer(null, '00000000-0000-0000-0000-0000000000f2', '[]', '[]') $$, '42501', null,
                 'a pending account can''t prepare a transfer');

select * from finish();
rollback;
