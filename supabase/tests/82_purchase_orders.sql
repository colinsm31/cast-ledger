-- Purchase orders: create, edit, send, close and cancel (0120).
begin;
\ir helpers/setup.psql

select plan(27);

insert into vendors (id, name, email) values
  ('00000000-0000-0000-0000-0000000007e1', 'Racquet Supply Co', 'orders@racquetsupply.test'),
  ('00000000-0000-0000-0000-0000000007e2', 'Old Supplier', null);
update vendors set is_active = false where id = '00000000-0000-0000-0000-0000000007e2';

-- Admins only ---------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null) $$,
  '42501', 'Only an admin can create or change purchase orders', 'staff can''t create a purchase order');
select throws_ok($$ insert into purchase_orders (vendor_id) values ('00000000-0000-0000-0000-0000000007e1') $$,
                 '42501', null, 'nobody writes purchase orders directly');

-- Creating -----------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table po as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":12,"unit_cost":7.50,"vendor_sku":" RS-16 "},
    {"product_id":"00000000-0000-0000-0000-0000000000b2","qty":2,"unit_cost":140}]', '  Rush please ') as id;

select results_eq(
  $$ select number >= 1001, status, note, created_by, sent_at is null from purchase_orders where id = (select id from po) $$,
  $$ values (true, 'draft'::text, 'Rush please'::text, '00000000-0000-0000-0000-0000000000a2'::uuid, true) $$,
  'an admin creates a draft order, numbered from 1001, with a trimmed note');
select results_eq(
  $$ select line_no, product_id, qty_ordered, unit_cost, vendor_sku, qty_received
       from po_lines where purchase_order_id = (select id from po) order by line_no $$,
  $$ values (1, '00000000-0000-0000-0000-0000000000b1'::uuid, 12.000::numeric, 7.50::numeric, 'RS-16'::text, 0::numeric),
            (2, '00000000-0000-0000-0000-0000000000b2'::uuid, 2.000::numeric, 140.00::numeric, null::text, 0::numeric) $$,
  'its lines keep the order, quantities, costs and vendor SKUs');

select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e2',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]', null) $$,
  '22023', 'Old Supplier is inactive; make it active to order from it', 'an inactive vendor can''t get a new order');
select throws_ok($$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1', '[]', null) $$,
                 '22023', 'Add at least one product to the order', 'an order needs a line');
select throws_ok($$ select save_purchase_order(null, null, '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]', null) $$,
                 '22023', 'Choose a vendor for the order', 'an order needs a vendor');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1},
         {"product_id":"00000000-0000-0000-0000-0000000000b1","qty":2}]', null) $$,
  '22023', 'TestBrand Test String 16 is on the order twice; put it on one line', 'a product goes on one line');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":0}]', null) $$,
  '22023', 'Line 1: the quantity must be more than 0', 'a quantity must be positive');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1.3}]', null) $$,
  'P0001', 'Quantity 1.3 must be a whole number or a half, like 2 or 2.5', 'a quantity is whole or a half');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":1.5}]', null) $$,
  '22023', 'TestBrand Test Racquet 100 is tracked by unit; order whole units', 'racquets are ordered whole');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_cost":1.005}]', null) $$,
  'P0001', 'Unit cost 1.005 has more than 2 decimal places', 'a unit cost is in cents');
select throws_ok(
  $$ select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_cost":-1}]', null) $$,
  '22023', 'Line 1: the unit cost can''t be negative', 'a unit cost can''t be negative');
select is((select count(*)::int from purchase_orders), 1, 'a refused order leaves nothing behind');

-- Editing ------------------------------------------------------------------------
select lives_ok(
  $$ select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":3,"unit_cost":135}]', null) $$,
  'an admin edits a draft: a line changed, a line removed');
select results_eq(
  $$ select line_no, qty_ordered, unit_cost, note from po_lines l join purchase_orders o on o.id = l.purchase_order_id
      where o.id = (select id from po) $$,
  $$ values (1, 3.000::numeric, 135.00::numeric, null::text) $$,
  'the edit replaces the lines and note');

-- Sending, then something received (as 0121 will do) -------------------------------
select is(set_purchase_order_status((select id from po), 'send'), 'sent', 'an admin marks the order sent');
select results_eq($$ select status, sent_by from purchase_orders where id = (select id from po) $$,
                  $$ values ('sent'::text, '00000000-0000-0000-0000-0000000000a2'::uuid) $$, 'who sent it is recorded');
select tests.clear_authentication();
update po_lines set qty_received = 2 where purchase_order_id = (select id from po);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');

select throws_ok(
  $$ select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":4}]', null) $$,
  '22023', 'TestBrand Test Racquet 100 has been received on PO-' || (select number from purchase_orders) || '; it stays on the order',
  'a line with something received can''t be removed');
select throws_ok(
  $$ select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":1}]', null) $$,
  '22023', '2 of TestBrand Test Racquet 100 have been received; the order can''t be for fewer',
  'a line can''t drop below what''s been received');
select lives_ok(
  $$ select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":4},
         {"product_id":"00000000-0000-0000-0000-0000000000b2","qty":2}]', null) $$,
  'a sent order can grow, and a received line can go down to what''s in');
select throws_ok(
  $$ select set_purchase_order_status((select id from po), 'cancel') $$,
  '22023', 'Items have been received on PO-' || (select number from purchase_orders) || '; close it instead',
  'an order with something received can''t be cancelled');
select is(set_purchase_order_status((select id from po), 'close'), 'closed', 'an admin closes it short');
select throws_ok(
  $$ select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e1',
       '[{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":3}]', null) $$,
  '22023', 'PO-' || (select number from purchase_orders) || ' is closed; it can''t be changed', 'a closed order can''t be edited');

-- Cancelling ------------------------------------------------------------------------
create temp table po2 as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]', null) as id;
select throws_ok($$ select set_purchase_order_status((select id from po2), 'close') $$, '22023',
                 'Nothing has been received on PO-' || (select max(number) from purchase_orders) || '; cancel it instead',
                 'an order with nothing received is cancelled, not closed');
select is(set_purchase_order_status((select id from po2), 'cancel'), 'cancelled', 'an admin cancels an order');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select is((select count(*)::int from purchase_orders), 2, 'staff read purchase orders');

select * from finish();
rollback;
