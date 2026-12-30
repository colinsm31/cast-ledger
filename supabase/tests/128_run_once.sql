-- Refunds, stock and credit sent twice are saved once (0169).
begin;
\ir helpers/setup.psql

select plan(35);

create function tests.id(n integer) returns uuid language sql as $$ select ('11111111-1111-4111-8111-' || lpad(n::text, 12, '0'))::uuid $$;
create function tests.strings() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000b1'::uuid $$;
create function tests.on_hand() returns numeric language sql as $$
  select sum(qty) from inventory_txns where product_id = tests.strings();
$$;
create function tests.adjust(n integer, p_qty numeric) returns jsonb language sql as $$
  select run_once(tests.id(n), 'adjust_stock', jsonb_build_object('p_product_id', tests.strings(), 'p_qty', p_qty, 'p_note', null));
$$;
-- Runs an action twice under one id; true when both answers are the same.
create function tests.twice(n integer, p_action text, p_args jsonb) returns boolean language plpgsql as $$
declare
  v_first jsonb := run_once(tests.id(n), p_action, p_args);
begin
  return v_first = run_once(tests.id(n), p_action, p_args) and v_first ->> 'id' = tests.id(n)::text;
end;
$$;
grant execute on all functions in schema tests to authenticated;

-- Who can use it ---------------------------------------------------------------------------------
select tests.create_staff('00000000-0000-0000-0000-0000000000a3', 'new@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a3');
select throws_ok($$ select tests.adjust(1, 1) $$, '42501', null, 'not an account waiting for approval');
select throws_ok($$ select * from saved_requests $$, '42501', null, 'the saved requests can''t be read');
select tests.act_as_anon();
select throws_ok($$ select run_once(gen_random_uuid(), 'adjust_stock', '{}') $$, '42501', null, 'nor anyone signed out');

-- A repeat ---------------------------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select is(tests.adjust(1, -2), tests.adjust(1, -2), 'the repeat gets the first answer');
select is(tests.on_hand(), 8::numeric, 'and the stock moves once');
select lives_ok($$ select tests.adjust(2, -2) $$, 'the same change under another id is another change');
select is(tests.on_hand(), 6::numeric, 'and moves stock again');
select throws_like($$ select tests.adjust(1, -3) $$, 'Your last try did save%', 'the same id with other contents: refused');
select throws_like($$ select run_once(tests.id(1), 'receive_stock', '{}') $$, 'Your last try did save%', 'or for another action');
select is(tests.on_hand(), 6::numeric, 'and nothing moved');

-- A refused action leaves its id free
select throws_ok($$ select tests.adjust(3, 0.3) $$, null, null, 'a refused change is refused as before');
select lives_ok($$ select tests.adjust(3, 1) $$, 'and can be corrected under the same id');

-- What it takes -----------------------------------------------------------------------------------------
select throws_like($$ select run_once(tests.id(9), 'set_user_role', '{}') $$, 'Unknown action%', 'only the listed actions');
select throws_like($$ select run_once(tests.id(9), 'adjust_stock', '{"p_product":"x"}') $$, 'Unknown details%', 'only their own details');
select throws_ok($$ select run_once(null, 'adjust_stock', '{}') $$, '22023', null, 'an id is needed');
select throws_ok($$ select run_once(tests.id(9), 'adjust_stock', '[]') $$, '22023', null, 'and details');
select throws_ok($$ select run_once(tests.id(9), 'add_store_credit',
  '{"p_customer_id":"00000000-0000-0000-0000-0000000000c1","p_amount":5,"p_reason":null}') $$, '42501', null,
  'each action still checks who may use it');

-- Each action, sent twice ---------------------------------------------------------------------------------
select tests.clear_authentication();
insert into gift_cards (id, code) values ('00000000-0000-0000-0000-0000000000e1', 'GC-ONCE');
insert into vendors (id, name) values ('00000000-0000-0000-0000-0000000000e2', 'Once Vendor');
select tests.add_eastside();
select tests.at_store(tests.main_store());
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');

select ok(tests.twice(10, 'receive_stock', jsonb_build_object('p_product_id', tests.strings(), 'p_qty', 3, 'p_unit_cost', null, 'p_location', null, 'p_note', 'x')), 'stock received');
select is(tests.on_hand(), 10::numeric, 'once');
select ok(tests.twice(11, 'receive_units', '{"p_product_id":"00000000-0000-0000-0000-0000000000b2","p_barcodes":[null,"ONCE-1"]}'), 'frames received');
select is((select count(*)::int from product_units where product_id = '00000000-0000-0000-0000-0000000000b2'), 2, 'once');
select ok(tests.twice(12, 'add_store_credit', '{"p_customer_id":"00000000-0000-0000-0000-0000000000c1","p_amount":5,"p_reason":null}'), 'store credit added');
select ok(tests.twice(13, 'adjust_gift_card', '{"p_gift_card_id":"00000000-0000-0000-0000-0000000000e1","p_amount":7.5,"p_reason":null}'), 'gift card value added');
select is((select sum(amount) from store_credit_txns) + (select sum(amount) from gift_card_txns), 12.5, 'once each');

-- A partial refund: without this, a repeat refunded a second one.
create temp table made as
  select record_sale(jsonb_build_array(jsonb_build_object('product_id', tests.strings(), 'qty', 2, 'unit_price', 20)),
                     null, '[{"method":"cash","amount":43.30}]', null) as sale_id;
select ok(tests.twice(14, 'record_refund', jsonb_build_object('p_sale_id', sale_id,
    'p_lines', jsonb_build_array(jsonb_build_object('sale_line_id', (select id from sale_lines where sale_lines.sale_id = made.sale_id), 'qty', 1)),
    'p_payments', '[{"method":"cash","amount":21.65}]'::jsonb, 'p_reason', null, 'p_note', null)), 'one of two refunded') from made;
select is((select count(*)::int from refunds), 1, 'once');

-- Drafts and orders
select ok(tests.twice(15, 'save_stock_transfer', jsonb_build_object('p_transfer_id', null, 'p_to_location_id', '00000000-0000-0000-0000-0000000000f2',
  'p_lines', jsonb_build_array(jsonb_build_object('product_id', tests.strings(), 'qty', 4)), 'p_unit_ids', '[]'::jsonb, 'p_note', null)), 'a new transfer');
select ok(tests.twice(16, 'save_purchase_order', jsonb_build_object('p_po_id', null, 'p_vendor_id', '00000000-0000-0000-0000-0000000000e2',
  'p_lines', jsonb_build_array(jsonb_build_object('product_id', tests.strings(), 'qty', 6)), 'p_note', null, 'p_location_id', null)), 'a new order');
select ok(tests.twice(17, 'hold_ticket', '{"p_name":"Once","p_customer_id":null,"p_ticket":{"lines":[{"qty":1}]}}'), 'a held ticket');
select is((select count(*)::int from stock_transfers) + (select count(*)::int from purchase_orders) + (select count(*)::int from held_tickets), 3, 'one of each');

-- A part of a transfer checked in
select send_stock_transfer(id) from stock_transfers;
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select ok(tests.twice(18, 'receive_stock_transfer', jsonb_build_object('p_transfer_id', (select id from stock_transfers),
  'p_lines', jsonb_build_array(jsonb_build_object('product_id', tests.strings(), 'qty', 1)), 'p_unit_ids', '[]'::jsonb)), 'part of a transfer checked in');
select is((select qty_received from stock_transfer_lines), 1::numeric, 'once');

-- The same request from another store isn't a repeat
select throws_like($$ select tests.adjust(1, -2) $$, 'Your last try did save%', 'the store is part of the request');

-- Every listed action exists once, so its details can be read ------------------------------------------------
select tests.clear_authentication();
select is((select count(*)::int from pg_proc where pronamespace = 'public'::regnamespace and proname in
   ('record_refund', 'record_exchange', 'change_paid_string_job', 'receive_stock', 'adjust_stock', 'receive_units', 'receive_purchase_order',
    'receive_stock_transfer', 'count_stock_scan', 'save_purchase_order', 'save_stock_transfer', 'hold_ticket', 'add_store_credit',
    'adjust_gift_card', 'record_drawer_movement')), 15, 'one function for each action');

-- Old rows go
update saved_requests set created_at = now() - interval '8 days' where id = tests.id(1);
select tests.at_store(tests.main_store());
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.adjust(20, 1);
select tests.clear_authentication();
select is((select count(*)::int from saved_requests where id = tests.id(1)), 0, 'requests over 7 days old are cleared');

select * from finish();
rollback;
