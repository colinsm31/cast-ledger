-- Stock counts: start one, scan products and frames, type numbers (0131).
begin;
\ir helpers/setup.psql

select plan(31);

-- Products in the plain test category: two brands, an inactive one with stock
-- and an inactive one without.
insert into products (id, category_id, brand, name, sell_price, cost, barcode, is_active) values
  ('00000000-0000-0000-0000-0000000009e1', '00000000-0000-0000-0000-0000000000d1', 'Wilson', 'Grip A', 10, 4, '400000000001', true),
  ('00000000-0000-0000-0000-0000000009e2', '00000000-0000-0000-0000-0000000000d1', 'Head',   'Grip B', 10, 4, '400000000002', true),
  ('00000000-0000-0000-0000-0000000009e3', '00000000-0000-0000-0000-0000000000d1', 'Wilson', 'Old Grip', 10, 4, null, true),
  ('00000000-0000-0000-0000-0000000009e4', '00000000-0000-0000-0000-0000000000d1', 'Wilson', 'Gone Grip', 10, 4, null, true);
insert into inventory_txns (txn_type, product_id, qty) values
  ('receive', '00000000-0000-0000-0000-0000000009e1', 5),
  ('receive', '00000000-0000-0000-0000-0000000009e3', 3);
update products set is_active = false
 where id in ('00000000-0000-0000-0000-0000000009e3', '00000000-0000-0000-0000-0000000009e4');

insert into gift_cards (code) values ('GC-COUNT-1');

-- Who can start one ------------------------------------------------------------------
select tests.create_staff('00000000-0000-0000-0000-0000000000a3', 'pending@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a3');
select throws_ok($$ select start_stock_count(null, null, null) $$, '42501', null,
                 'an account without staff access can''t start a count');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ insert into stock_counts (note) values ('x') $$, '42501', null,
                 'nobody writes counts directly');
select throws_ok($$ select start_stock_count(array['00000000-0000-0000-0000-0000000000d1'::uuid], array['Nope'], null) $$,
                 '22023', 'No products are in that part of the store', 'an area with no products is refused');
select throws_ok($$ select start_stock_count(array['00000000-0000-0000-0000-00000000dead'::uuid], null, null) $$,
                 '22023', 'One of the chosen categories no longer exists', 'an unknown category is refused');

-- Starting ------------------------------------------------------------------------------
create temp table sc as
select start_stock_count(array['00000000-0000-0000-0000-0000000000d1'::uuid], array[' Wilson ', 'Wilson'], '  Front wall  ') as id;
grant select on sc to authenticated;

select results_eq(
  $$ select number >= 1001, status, category_ids, brands, note, started_by from stock_counts where id = (select id from sc) $$,
  $$ values (true, 'open'::text, array['00000000-0000-0000-0000-0000000000d1'::uuid], array['Wilson'],
             'Front wall'::text, '00000000-0000-0000-0000-0000000000a1'::uuid) $$,
  'any staff member starts a count of some categories and brands, with a trimmed note');
select results_eq(
  $$ select product_id, in_area, counted_qty from stock_count_lines where stock_count_id = (select id from sc) order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000009e1'::uuid, true, null::numeric),
            ('00000000-0000-0000-0000-0000000009e3'::uuid, true, null::numeric) $$,
  'the area lists its active products and inactive ones that still have stock, all uncounted');
select throws_ok($$ select start_stock_count(null, null, null) $$, '22023',
                 (select format('SC-%s is still open; post or cancel it before starting another', number)
                    from stock_counts where id = (select id from sc)),
                 'only one count is open at a time');

-- Scanning products -------------------------------------------------------------------------
select count_stock_scan((select id from sc), '400000000001');
select is((count_stock_scan((select id from sc), ' 400000000001 ') ->> 'counted_qty')::numeric, 2::numeric,
          'each scan of a product adds 1');
select results_eq(
  $$ select counted_by, counted_at is not null from stock_count_lines
      where stock_count_id = (select id from sc) and product_id = '00000000-0000-0000-0000-0000000009e1' $$,
  $$ values ('00000000-0000-0000-0000-0000000000a1'::uuid, true) $$,
  'the line remembers who counted it and when');
select is(count_stock_scan((select id from sc), '012345678905') - 'product_id',
          jsonb_build_object('kind', 'product', 'label', 'TestBrand Test String 16', 'counted_qty', 1.000, 'in_area', false),
          'a product from outside the area is counted as an extra line');
select is(count_stock_scan((select id from sc), '0012345678905') ->> 'counted_qty', '2.000',
          'a UPC-A scanned as its EAN-13 twin (or back) counts the same product');
select throws_ok($$ select count_stock_scan((select id from sc), '098765432109') $$, '22023',
                 'TestBrand Test Racquet 100 is counted by frame; scan each frame''s own label',
                 'a racquet model''s UPC asks for the frames instead');
select throws_ok($$ select count_stock_scan((select id from sc), 'NOPE-1') $$, '22023',
                 'No product or frame has the barcode NOPE-1', 'an unknown barcode is refused');
select throws_ok($$ select count_stock_scan((select id from sc), '  ') $$, '22023',
                 'Scan or type a barcode', 'an empty scan is refused');
select throws_ok($$ select count_stock_scan((select id from sc), 'GC-COUNT-1') $$, '22023',
                 'GC-COUNT-1 is a gift card, not stock', 'a gift card isn''t stock');

-- Scanning frames -------------------------------------------------------------------------------
select receive_units('00000000-0000-0000-0000-0000000000b2', '["RC-1", "RC-2", null]');
select is(count_stock_scan((select id from sc), 'RC-1') - 'unit_id' - 'product_id',
          jsonb_build_object('kind', 'unit', 'label', 'TestBrand Test Racquet 100', 'barcode', 'RC-1',
                             'unit_status', 'in_stock', 'already_seen', false, 'in_area', false),
          'a frame''s barcode marks that frame seen');
select is((count_stock_scan((select id from sc), 'RC-1') ->> 'already_seen')::boolean, true,
          'scanning it again says it was already seen');
select is((select count(*)::int from stock_count_units where stock_count_id = (select id from sc)), 1,
          'and the frame is seen once');
select is((select counted_qty from stock_count_lines
            where stock_count_id = (select id from sc) and product_id = '00000000-0000-0000-0000-0000000000b2'),
          null::numeric, 'a racquet''s line has no typed number; its frames are its count');

select is(set_stock_count_unit_seen((select id from sc),
            (select id from product_units where product_id = '00000000-0000-0000-0000-0000000000b2' and barcode is null), true),
          true, 'a frame without a barcode is ticked by hand');
select is((select count(*)::int from stock_count_units where stock_count_id = (select id from sc)), 2, 'and counts as seen');
select set_stock_count_unit_seen((select id from sc), (select id from product_units where barcode = 'RC-1'), false);
select is((select count(*)::int from stock_count_units u join product_units p on p.id = u.product_unit_id
            where u.stock_count_id = (select id from sc) and p.barcode = 'RC-1'), 0, 'and a mis-scan is unticked');
select results_eq(
  $$ select barcode, status, seen from stock_count_frames where stock_count_id = (select id from sc) order by barcode nulls last $$,
  $$ values ('RC-1'::text, 'in_stock'::text, false), ('RC-2', 'in_stock', false), (null, 'in_stock', true) $$,
  'the count lists the racquet''s frames in stock, and which were seen');

-- Typing a number ------------------------------------------------------------------------------------
select is(set_stock_count_qty((select id from sc), '00000000-0000-0000-0000-0000000009e1', 7.5), 7.5,
          'a typed number replaces the scans, halves allowed');
select is((count_stock_scan((select id from sc), '400000000001') ->> 'counted_qty')::numeric, 8.5::numeric,
          'and scanning after it adds to it');
select throws_ok($$ select set_stock_count_qty((select id from sc), '00000000-0000-0000-0000-0000000009e1', 1.3) $$,
                 'P0001', 'Quantity 1.3 must be a whole number or a half, like 2 or 2.5', 'a count is whole or a half');
select throws_ok($$ select set_stock_count_qty((select id from sc), '00000000-0000-0000-0000-0000000009e1', -1) $$,
                 '22023', 'A count can''t be below 0', 'a count isn''t negative');
select throws_ok($$ select set_stock_count_qty((select id from sc), '00000000-0000-0000-0000-0000000000b2', 1) $$,
                 '22023', 'TestBrand Test Racquet 100 is counted by frame; scan each frame''s own label',
                 'a racquet''s number can''t be typed');
select set_stock_count_qty((select id from sc), '00000000-0000-0000-0000-0000000009e3', 0);
select set_stock_count_qty((select id from sc), '00000000-0000-0000-0000-0000000009e3', null);
select results_eq(
  $$ select counted_qty, counted_at, counted_by from stock_count_lines
      where stock_count_id = (select id from sc) and product_id = '00000000-0000-0000-0000-0000000009e3' $$,
  $$ values (null::numeric, null::timestamptz, null::uuid) $$,
  'clearing a number makes the line uncounted again');

-- A count that's no longer open -------------------------------------------------------------------------
select tests.clear_authentication();
update stock_counts set status = 'cancelled', cancelled_at = now() where id = (select id from sc);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select count_stock_scan((select id from sc), '400000000001') $$, '22023',
                 (select format('SC-%s is cancelled; nothing more can be counted in it', number)
                    from stock_counts where id = (select id from sc)),
                 'nothing is counted into a count that''s closed');
select isnt((select start_stock_count(null, null, null)), null::uuid, 'and a new one can start');

select * from finish();
rollback;
