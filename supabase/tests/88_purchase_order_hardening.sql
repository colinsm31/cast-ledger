-- Purchase orders and receiving after the 4C review (0126), plus the cases the
-- review found untested.
begin;
\ir helpers/setup.psql

select plan(26);

insert into vendors (id, name) values
  ('00000000-0000-0000-0000-0000000007e1', 'String House'),
  ('00000000-0000-0000-0000-0000000007e2', 'Other Vendor');
insert into products (id, category_id, name, is_active) values
  ('00000000-0000-0000-0000-0000000000b3', '00000000-0000-0000-0000-0000000000d1', 'Old Grip', false),
  ('00000000-0000-0000-0000-0000000000b5', '00000000-0000-0000-0000-0000000000d1', 'Counted Thing', true);
insert into products (id, category_id, brand, name) values
  ('00000000-0000-0000-0000-0000000000b4', '00000000-0000-0000-0000-0000000000d2', 'TestBrand', 'Second Racquet');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');

-- Saving: clear messages ---------------------------------------------------------
select throws_ok($$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
                     '[{"product_id":"00000000-0000-0000-0000-0000000000b3","qty":1}]', null) $$,
                 '22023', 'Old Grip is inactive; it can''t be added to an order', 'an inactive product can''t be ordered');
select throws_ok($$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
                     '[{"product_id":"not-an-id","qty":1}]', null) $$,
                 '22023', 'Line 1: choose a product', 'a bad product id says so');
select throws_ok($$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
                     '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":100000}]', null) $$,
                 '22023', 'Line 1: the quantity can be at most 99,999', 'too large a quantity says so');
select throws_ok($$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
                     '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_cost":99999999999}]', null) $$,
                 '22023', 'Line 1: that unit cost is too large', 'too large a cost says so');
select throws_ok($$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
                     '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"vendor_sku":true}]', null) $$,
                 '22023', 'Line 1: the vendor SKU must be text', 'a vendor SKU that isn''t text is refused');
select throws_ok(format($$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
                     '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"vendor_sku":"%s"}]', null) $$, repeat('x', 61)),
                 '22023', 'Line 1: keep the vendor SKU to 60 characters', 'too long a vendor SKU says so');
select throws_ok(format($$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
                     '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]', %L) $$, repeat('x', 1001)),
                 '22023', 'Keep the note to 1,000 characters', 'too long a note says so');

-- An order to receive against ---------------------------------------------------------
create temp table po as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6,"unit_cost":7.50},
    {"product_id":"00000000-0000-0000-0000-0000000000b2","qty":2,"unit_cost":140},
    {"product_id":"00000000-0000-0000-0000-0000000000b4","qty":2,"unit_cost":150},
    {"product_id":"00000000-0000-0000-0000-0000000000b5","qty":1}]', null) as id;
create temp view l as
  select product_id, id from po_lines where purchase_order_id = (select id from po);
create temp view po_no as select 'PO-' || number as label from purchase_orders where id = (select id from po);

-- Status changes ----------------------------------------------------------------------
select is(set_purchase_order_status((select id from po), 'send'), 'sent', 'sending an order marks it sent');
create temp table first_sent as select sent_at from purchase_orders where id = (select id from po);
select is(set_purchase_order_status((select id from po), 'send'), 'sent', 'sending it again is harmless');
select is((select sent_at from purchase_orders where id = (select id from po)), (select sent_at from first_sent),
          'and keeps the first sent time');
select throws_ok($$ select set_purchase_order_status((select id from po), 'archive') $$, '22023',
                 'Unknown purchase order action: archive', 'an unknown action is refused');

-- A product on an order can't switch tracking -----------------------------------------
select tests.clear_authentication();
select throws_like($$ update products set category_id = '00000000-0000-0000-0000-0000000000d2'
                     where id = '00000000-0000-0000-0000-0000000000b5' $$,
                   '%Counted Thing has stock history, so it can''t switch to unit tracking%',
                   'a product on a purchase order can''t switch to unit tracking');

-- Receiving: clear messages -----------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select receive_purchase_order((select id from po), '[{"po_line_id":"nope","qty":1}]', null) $$,
                 '22023', 'Each received line needs its order line', 'a bad line id says so');
select throws_ok(format($$ select receive_purchase_order(%L, jsonb_build_array(
                     jsonb_build_object('po_line_id', %L, 'qty', 1), jsonb_build_object('po_line_id', %L, 'qty', 1)), null) $$,
                   (select id from po), (select id from l where product_id = '00000000-0000-0000-0000-0000000000b1'),
                   (select id from l where product_id = '00000000-0000-0000-0000-0000000000b1')),
                 '22023', 'A line was sent twice; send each line once', 'a line sent twice is refused');
select throws_ok(format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', -1)), null) $$,
                   (select id from po), (select id from l where product_id = '00000000-0000-0000-0000-0000000000b1')),
                 '22023', 'The quantity of TestBrand Test String 16 can''t be negative', 'a negative quantity is refused');
select throws_ok(format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'barcodes', '[true]'::jsonb)), null) $$,
                   (select id from po), (select id from l where product_id = '00000000-0000-0000-0000-0000000000b2')),
                 '22023', 'Each barcode for TestBrand Test Racquet 100 must be text', 'a barcode that isn''t text is refused');
select throws_ok(format($$ select receive_purchase_order(%L, jsonb_build_array(
                     jsonb_build_object('po_line_id', %L, 'barcodes', '["RQ-77"]'::jsonb),
                     jsonb_build_object('po_line_id', %L, 'barcodes', '["RQ-77"]'::jsonb)), null) $$,
                   (select id from po), (select id from l where product_id = '00000000-0000-0000-0000-0000000000b2'),
                   (select id from l where product_id = '00000000-0000-0000-0000-0000000000b4')),
                 '22023', 'Barcode RQ-77 was scanned for two different lines', 'one barcode on two racquet lines is named');
select throws_ok(format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1)), %L) $$,
                   (select id from po), (select id from l where product_id = '00000000-0000-0000-0000-0000000000b1'), repeat('x', 501)),
                 '22023', 'Keep the note to 500 characters', 'too long a receipt note says so');

-- Receiving: what's taken -------------------------------------------------------------
select lives_ok(format($$ select receive_purchase_order(%L, jsonb_build_array(
                     jsonb_build_object('po_line_id', %L, 'qty', 2, 'unit_cost', null),
                     jsonb_build_object('po_line_id', %L, 'barcodes', '[]'::jsonb),
                     jsonb_build_object('po_line_id', %L, 'qty', 0)), null) $$,
                   (select id from po), (select id from l where product_id = '00000000-0000-0000-0000-0000000000b1'),
                   (select id from l where product_id = '00000000-0000-0000-0000-0000000000b2'),
                   (select id from l where product_id = '00000000-0000-0000-0000-0000000000b5')),
                'a delivery with an explicit empty cost, no frames and a zero line');
select results_eq(
  $$ select r.qty, r.unit_cost from po_receipt_lines r join po_lines pl on pl.id = r.po_line_id $$,
  $$ values (2.000::numeric, 7.50::numeric) $$,
  'only the line with something in is recorded, at the order''s cost');

-- Receiving: an admin's cost too large ----------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok(format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1, 'unit_cost', 99999999999)), null) $$,
                   (select id from po), (select id from l where product_id = '00000000-0000-0000-0000-0000000000b1')),
                 '22023', 'The unit cost of TestBrand Test String 16 is too large', 'too large a received cost says so');

-- The vendor can't change once something's in ---------------------------------------------
select throws_ok($$ select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e2',
                     '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null) $$,
                 '22023', (select format('PO-%s has items received from %s; its vendor can''t change', p.number, v.name)
                             from purchase_orders p join vendors v on v.id = p.vendor_id where p.id = (select id from po)),
                 'an order with something received keeps its vendor, and says why');

-- Cut down to what's in: the order closes itself (0126) -------------------------------------
select lives_ok($$ select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e1',
                    '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":2}]', null) $$,
                'an admin cuts the order down to what''s already in');
select results_eq($$ select status, closed_at is not null from purchase_orders where id = (select id from po) $$,
                  $$ values ('closed'::text, true) $$, 'a sent order with nothing open closes itself');
select throws_ok($$ select set_purchase_order_status((select id from po), 'cancel') $$, '22023',
                 (select label from po_no) || ' is already closed', 'a closed order takes no more status changes');

-- Into a cancelled order ---------------------------------------------------------------------
create temp table po2 as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]', null) as id;
select set_purchase_order_status((select id from po2), 'cancel');
select throws_ok(format($$ select receive_purchase_order(%L, jsonb_build_array(jsonb_build_object('po_line_id', %L, 'qty', 1)), null) $$,
                   (select id from po2), (select id from po_lines where purchase_order_id = (select id from po2))),
                 '22023', 'PO-' || (select number from purchase_orders where id = (select id from po2)) ||
                          ' is cancelled; nothing more can be received on it',
                 'a cancelled order takes no delivery');

select * from finish();
rollback;
