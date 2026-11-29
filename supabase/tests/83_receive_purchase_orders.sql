-- Receiving a delivery against its purchase order (0121).
begin;
\ir helpers/setup.psql

select plan(32);

insert into vendors (id, name) values ('00000000-0000-0000-0000-0000000007e1', 'Racquet Supply Co');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table po as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":12,"unit_cost":7.50},
    {"product_id":"00000000-0000-0000-0000-0000000000b2","qty":3,"unit_cost":140}]', null) as id;
create temp view string_line as
  select id from po_lines where product_id = '00000000-0000-0000-0000-0000000000b1';
create temp view racquet_line as
  select id from po_lines where product_id = '00000000-0000-0000-0000-0000000000b2';
grant select on po, string_line, racquet_line to authenticated;

-- A draft isn't received ------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1)), null) $$,
         (select id from po), (select id from string_line)),
  '22023', 'PO-' || (select number from purchase_orders) || ' is still a draft; an admin marks it sent before it''s received',
  'a draft order can''t be received');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select set_purchase_order_status((select id from po), 'send');

-- A first, partial delivery, checked in by staff --------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
create temp table receipt1 as
select receive_purchase_order((select id from po),
  jsonb_build_array(
    jsonb_build_object('po_line_id', (select id from string_line), 'qty', 5),
    jsonb_build_object('po_line_id', (select id from racquet_line), 'barcodes', jsonb_build_array('RQ-101', '', 'RQ-103')),
    jsonb_build_object('po_line_id', (select id from racquet_line), 'qty', 0)) - 2,
  ' Box 1 of 2 ') as id;

select results_eq(
  $$ select received_by, note from po_receipts where id = (select id from receipt1) $$,
  $$ values ('00000000-0000-0000-0000-0000000000a1'::uuid, 'Box 1 of 2'::text) $$,
  'staff check in a delivery, with who did it and a note');
select results_eq(
  $$ select l.product_id, r.qty, r.unit_cost from po_receipt_lines r join po_lines l on l.id = r.po_line_id
      where po_receipt_id = (select id from receipt1) order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000000b1'::uuid, 5.000::numeric, 7.50::numeric),
            ('00000000-0000-0000-0000-0000000000b2'::uuid, 3.000::numeric, 140.00::numeric) $$,
  'each line records how many came in, at the order''s cost');
select results_eq(
  $$ select txn_type, qty, unit_cost, note, user_id from inventory_txns
      where id = (select inventory_txn_id from po_receipt_lines where po_line_id = (select id from string_line)) $$,
  $$ values ('receive'::text, 5.000::numeric, 7.50::numeric, 'PO-' || (select number from purchase_orders), '00000000-0000-0000-0000-0000000000a1'::uuid) $$,
  'counted stock goes on the ledger as a receipt naming the order');
select is((select on_hand from product_stock where product_id = '00000000-0000-0000-0000-0000000000b1'), 15::numeric,
          'the string''s stock goes up by what arrived');
select results_eq(
  $$ select coalesce(barcode, '(none)'), status, po_line_id = (select id from racquet_line), created_by
       from product_units where product_id = '00000000-0000-0000-0000-0000000000b2' order by barcode nulls last $$,
  $$ values ('RQ-101'::text, 'in_stock'::text, true, '00000000-0000-0000-0000-0000000000a1'::uuid),
            ('RQ-103', 'in_stock', true, '00000000-0000-0000-0000-0000000000a1'::uuid),
            ('(none)', 'in_stock', true, '00000000-0000-0000-0000-0000000000a1'::uuid) $$,
  'each racquet frame becomes a unit in stock, a blank barcode left to label later');
select results_eq(
  $$ select product_id, qty_received from po_lines where purchase_order_id = (select id from po) order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000000b1'::uuid, 5.000::numeric), ('00000000-0000-0000-0000-0000000000b2', 3.000) $$,
  'the order keeps count of what''s in');
select is((select status from purchase_orders where id = (select id from po)), 'sent', 'with string still open, the order stays open');
select is((select cost from products where id = '00000000-0000-0000-0000-0000000000b1'), 7.50::numeric,
          'the product''s cost becomes the latest received cost');

-- What's refused ------------------------------------------------------------------------
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 8)), null) $$,
         (select id from po), (select id from string_line)),
  '22023', 'Only 7 of TestBrand Test String 16 are still open on PO-' || (select number from purchase_orders) ||
           '; an admin can add more to the order first',
  'nothing beyond the open quantity is taken');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1, 'unit_cost', 7.00)), null) $$,
         (select id from po), (select id from string_line)),
  '42501', 'Only an admin can change a cost while receiving', 'staff can''t change the cost');
select lives_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1, 'unit_cost', 7.50)), null) $$,
         (select id from po), (select id from string_line)),
  'staff can send the order''s own cost back unchanged');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1.25)), null) $$,
         (select id from po), (select id from string_line)),
  'P0001', 'Quantity 1.25 must be a whole number or a half, like 2 or 2.5', 'a received quantity is whole or a half');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 0)), null) $$,
         (select id from po), (select id from string_line)),
  '22023', 'Enter what arrived', 'a receipt with nothing on it is refused');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'barcodes', '["X"]'::jsonb)), null) $$,
         (select id from po), (select id from string_line)),
  '22023', 'TestBrand Test String 16 is counted, not tracked by unit; enter a quantity', 'counted stock takes a quantity');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1)), null) $$,
         (select id from po), gen_random_uuid()),
  '22023', 'That line isn''t on PO-' || (select number from purchase_orders), 'a line from elsewhere is refused');
select throws_ok(
  format($$ select receive_purchase_order(%L, '[{"qty":1}]', null) $$, (select id from po)),
  '22023', 'Each received line needs its order line', 'a received line with no order line says so');
select is((select count(*)::int from po_receipts), 2, 'a refused receipt leaves nothing behind');

-- Racquet barcodes ----------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":12,"unit_cost":7.50},
    {"product_id":"00000000-0000-0000-0000-0000000000b2","qty":6,"unit_cost":140}]', null);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 2)), null) $$,
         (select id from po), (select id from racquet_line)),
  '22023', 'TestBrand Test Racquet 100 is tracked by unit; scan each frame (or leave its barcode blank)',
  'a racquet line takes barcodes');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'barcodes', '["RQ-200","RQ-200"]'::jsonb)), null) $$,
         (select id from po), (select id from racquet_line)),
  '22023', 'The same barcode was scanned twice for TestBrand Test Racquet 100', 'one barcode per frame');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'barcodes', '["RQ-101"]'::jsonb)), null) $$,
         (select id from po), (select id from racquet_line)),
  'P0001', null, 'a barcode already on a unit is refused');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'barcodes', '["012345678905"]'::jsonb)), null) $$,
         (select id from po), (select id from racquet_line)),
  'P0001', null, 'a barcode belonging to a product is refused');

-- An admin enters a new cost; the rest arrives -------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(
              jsonb_build_object('po_line_id', %L, 'qty', 6, 'unit_cost', 7.25),
              jsonb_build_object('po_line_id', %L, 'barcodes', '["RQ-104","RQ-105","RQ-106"]'::jsonb)), null) $$,
         (select id from po), (select id from string_line), (select id from racquet_line)),
  'an admin receives the rest at a new cost');
select is((select cost from products where id = '00000000-0000-0000-0000-0000000000b1'), 7.25::numeric,
          'the product''s cost follows the latest delivery');
select results_eq(
  $$ select status, closed_by from purchase_orders where id = (select id from po) $$,
  $$ values ('closed'::text, '00000000-0000-0000-0000-0000000000a2'::uuid) $$,
  'once everything is in, the order closes itself');
select is((select count(*)::int from product_units where product_id = '00000000-0000-0000-0000-0000000000b2' and status = 'in_stock'),
          6, 'six racquets in stock');
select throws_ok(
  format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1)), null) $$,
         (select id from po), (select id from string_line)),
  '22023', 'PO-' || (select number from purchase_orders) || ' is closed; nothing more can be received on it',
  'a closed order takes nothing more');

-- Nobody writes receipts directly ---------------------------------------------------------
select throws_ok($$ insert into po_receipts (purchase_order_id) values ((select id from po)) $$, '42501', null,
                 'receipts are written only by receiving');
select throws_ok($$ update po_lines set qty_received = 0 $$, '42501', null, 'received counts change only by receiving');

-- 0121's fix to save_purchase_order: a line missing a key is refused plainly -------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1"}]', null) $$,
  '22023', 'Line 1: enter a quantity', 'a line with no quantity says so');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1', '[{"qty":1}]', null) $$,
  '22023', 'Line 1: choose a product', 'a line with no product says so');

-- A pending account can't receive --------------------------------------------------------
select tests.clear_authentication();
select tests.create_staff('00000000-0000-0000-0000-0000000000a3', 'pending@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a3');
select throws_ok($$ select receive_purchase_order(gen_random_uuid(), '[]', null) $$, '42501', null,
                 'an account waiting for approval can''t receive');

select * from finish();
rollback;
