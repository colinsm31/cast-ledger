-- Stock counts: review the differences and post them (0132).
begin;
\ir helpers/setup.psql

select plan(28);

-- Products in the plain test category, counted by quantity:
--   e1 5 on hand (cost 4), counted 4 by scanning
--   e2 2 on hand, counted 2, then one sold during the count
--   e3 3 on hand, counted 2.5 (string in half sets)
--   e5 4 on hand, not counted, counted as 0 when posting
--   e6 6 on hand, not counted, left as it is
insert into products (id, category_id, brand, name, sell_price, cost, barcode) values
  ('00000000-0000-0000-0000-0000000009e1', '00000000-0000-0000-0000-0000000000d1', 'Wilson', 'Grip A', 10, 4, '400000000001'),
  ('00000000-0000-0000-0000-0000000009e2', '00000000-0000-0000-0000-0000000000d1', 'Wilson', 'Grip B', 10, 4, null),
  ('00000000-0000-0000-0000-0000000009e3', '00000000-0000-0000-0000-0000000000d1', 'Head', 'Reel', 10, 2, null),
  ('00000000-0000-0000-0000-0000000009e5', '00000000-0000-0000-0000-0000000000d1', 'Head', 'Lost Grip', 10, 3, null),
  ('00000000-0000-0000-0000-0000000009e6', '00000000-0000-0000-0000-0000000000d1', 'Head', 'Back Room Grip', 10, 3, null);
insert into inventory_txns (txn_type, product_id, qty) values
  ('receive', '00000000-0000-0000-0000-0000000009e1', 5), ('receive', '00000000-0000-0000-0000-0000000009e2', 2),
  ('receive', '00000000-0000-0000-0000-0000000009e3', 3), ('receive', '00000000-0000-0000-0000-0000000009e5', 4),
  ('receive', '00000000-0000-0000-0000-0000000009e6', 6);

-- Racquet frames: RC-1 in stock and seen, RC-2 in stock and not seen (missing),
-- RC-3 retired and seen (found), RC-4 sold and seen (to check), RC-5 received
-- after the count began and not seen (left alone).
insert into product_units (product_id, barcode, status) values
  ('00000000-0000-0000-0000-0000000000b2', 'RC-1', 'in_stock'),
  ('00000000-0000-0000-0000-0000000000b2', 'RC-2', 'in_stock'),
  ('00000000-0000-0000-0000-0000000000b2', 'RC-3', 'retired'),
  ('00000000-0000-0000-0000-0000000000b2', 'RC-4', 'sold');

-- Counting ------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
create temp table sc as
select start_stock_count(array['00000000-0000-0000-0000-0000000000d1'::uuid], null, null) as id;
grant select on sc to authenticated;
select count_stock_scan((select id from sc), code) from unnest(array['400000000001', '400000000001', '400000000001',
                                                                      '400000000001', 'RC-1', 'RC-3', 'RC-4']) code;
select set_stock_count_qty((select id from sc), '00000000-0000-0000-0000-0000000009e2', 2);
select set_stock_count_qty((select id from sc), '00000000-0000-0000-0000-0000000009e3', 2.5);

-- Later, while the count is still open: one Grip B is sold and a new frame comes in.
select tests.clear_authentication();
insert into inventory_txns (txn_type, product_id, qty, created_at)
values ('sell', '00000000-0000-0000-0000-0000000009e2', -1, now() + interval '1 minute');
insert into product_units (product_id, barcode, status, created_at)
values ('00000000-0000-0000-0000-0000000000b2', 'RC-5', 'in_stock', now() + interval '1 minute');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');

-- Review ------------------------------------------------------------------------------
select results_eq(
  $$ select product_id, counted_qty, expected_qty, variance, unit_cost, variance_value
       from stock_count_review((select id from sc)) where not is_serialized order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000009e1'::uuid, 4::numeric, 5::numeric, -1::numeric, 4.00::numeric, -4.00::numeric),
            ('00000000-0000-0000-0000-0000000009e2', 2, 2, 0, 4.00, 0.00),
            ('00000000-0000-0000-0000-0000000009e3', 2.5, 3, -0.5, 2.00, -1.00),
            ('00000000-0000-0000-0000-0000000009e5', null, null, null, 3.00, null),
            ('00000000-0000-0000-0000-0000000009e6', null, null, null, 3.00, null) $$,
  'the review compares each count with what was on hand when it was counted: a sale since isn''t a shortage');
select results_eq(
  $$ select barcode, outcome from stock_count_frames where stock_count_id = (select id from sc) order by barcode $$,
  $$ values ('RC-1'::text, 'found'::text), ('RC-2', 'missing'), ('RC-3', 'back_in_stock'), ('RC-4', 'check'), ('RC-5', 'new') $$,
  'each frame says what posting will do with it');
select results_eq(
  $$ select counted_qty, expected_qty, variance from stock_count_review((select id from sc)) where is_serialized $$,
  $$ values (2::numeric, 2::numeric, 0::numeric) $$,
  'a racquet''s line counts frames seen against frames in stock when the count began');

-- Who can post, and what's checked ----------------------------------------------------------
select throws_ok($$ select post_stock_count((select id from sc), null, null) $$, '42501',
                 'Only an admin can post or cancel a stock count', 'staff can''t post a count');
select throws_ok($$ select cancel_stock_count((select id from sc)) $$, '42501',
                 'Only an admin can post or cancel a stock count', 'or cancel one');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select post_stock_count((select id from sc), null, '{"00000000-0000-0000-0000-0000000000b1": "x"}') $$,
                 '22023', (select format('A reason was given for a product that isn''t in SC-%s', number)
                             from stock_counts where id = (select id from sc)),
                 'a reason must be for a product in the count');
select throws_ok($$ select post_stock_count((select id from sc), null,
                     jsonb_build_object('00000000-0000-0000-0000-0000000009e1', repeat('x', 201))) $$,
                 '22023', 'Keep each reason to 200 characters', 'a reason is at most 200 characters');
select throws_ok($$ select post_stock_count((select id from sc), null, '["x"]') $$,
                 '22023', 'Reasons must be given per product', 'reasons are given per product');
select throws_ok($$ select post_stock_count((select id from sc), array['00000000-0000-0000-0000-0000000009e1'::uuid], null) $$,
                 '22023', (select format('Only products in SC-%s that haven''t been counted can be counted as 0', number)
                             from stock_counts where id = (select id from sc)),
                 'only an uncounted product can be counted as 0');

-- Posting ------------------------------------------------------------------------------------
select is(
  post_stock_count((select id from sc), array['00000000-0000-0000-0000-0000000009e5'::uuid],
                   '{"00000000-0000-0000-0000-0000000009e1": "  Torn packs ", "00000000-0000-0000-0000-0000000009e3": ""}'),
  '{"adjusted": 3, "units_up": 1, "units_down": -6.5, "frames_retired": 1, "frames_back": 1}'::jsonb,
  'an admin posts the count and is told what changed');

select results_eq(
  $$ select product_id, txn_type, qty, note, user_id from inventory_txns
      where stock_count_id = (select id from sc) order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000009e1'::uuid, 'adjust'::text, -1::numeric,
             (select 'Stock count SC-' || number || ': Torn packs' from stock_counts where id = (select id from sc)),
             '00000000-0000-0000-0000-0000000000a2'::uuid),
            ('00000000-0000-0000-0000-0000000009e3', 'adjust', -0.5,
             (select 'Stock count SC-' || number from stock_counts where id = (select id from sc)),
             '00000000-0000-0000-0000-0000000000a2'),
            ('00000000-0000-0000-0000-0000000009e5', 'adjust', -4,
             (select 'Stock count SC-' || number from stock_counts where id = (select id from sc)),
             '00000000-0000-0000-0000-0000000000a2') $$,
  'each difference is a recorded adjustment from the count, with the reason when one was given');
select results_eq(
  $$ select product_id, on_hand from product_stock
      where product_id in ('00000000-0000-0000-0000-0000000009e1', '00000000-0000-0000-0000-0000000009e2',
                           '00000000-0000-0000-0000-0000000009e3', '00000000-0000-0000-0000-0000000009e5',
                           '00000000-0000-0000-0000-0000000009e6')
      order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000009e1'::uuid, 4::numeric), ('00000000-0000-0000-0000-0000000009e2', 1),
            ('00000000-0000-0000-0000-0000000009e3', 2.5), ('00000000-0000-0000-0000-0000000009e5', 0),
            ('00000000-0000-0000-0000-0000000009e6', 6) $$,
  'stock is now what was counted (less the sale since), and an uncounted product is left as it was');
select is((select count(*)::int from inventory_txns where stock_count_id = (select id from sc)
            and product_id = '00000000-0000-0000-0000-0000000009e2'), 0,
          'a product sold during the count gets no adjustment');

select results_eq(
  $$ select barcode, status from product_units where product_id = '00000000-0000-0000-0000-0000000000b2' order by barcode $$,
  $$ values ('RC-1'::text, 'in_stock'::text), ('RC-2', 'retired'), ('RC-3', 'in_stock'), ('RC-4', 'sold'), ('RC-5', 'in_stock') $$,
  'a missing frame is retired, a retired one found goes back in stock, the rest are left alone');
select results_eq(
  $$ select u.barcode, c.from_status, c.to_status, c.reason, c.changed_by
       from unit_status_changes c join product_units u on u.id = c.product_unit_id
      where c.stock_count_id = (select id from sc) order by u.barcode $$,
  $$ values ('RC-2'::text, 'in_stock'::text, 'retired'::text,
             (select 'Not found in stock count SC-' || number from stock_counts where id = (select id from sc)),
             '00000000-0000-0000-0000-0000000000a2'::uuid),
            ('RC-3', 'retired', 'in_stock',
             (select 'Found in stock count SC-' || number from stock_counts where id = (select id from sc)),
             '00000000-0000-0000-0000-0000000000a2') $$,
  'and each frame''s history names the count');
select is((select count(*)::int from unit_status_changes where stock_count_id is not null
            and stock_count_id <> (select id from sc)), 0, 'nothing else is marked as from a count');

select results_eq(
  $$ select status, posted_by, posted_at is not null from stock_counts where id = (select id from sc) $$,
  $$ values ('posted'::text, '00000000-0000-0000-0000-0000000000a2'::uuid, true) $$,
  'the count is posted, by the admin');
select results_eq(
  $$ select product_id, counted_qty, expected_qty, variance, reason from stock_count_review((select id from sc))
      order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000000b2'::uuid, 2::numeric, 2::numeric, 0::numeric, null::text),
            ('00000000-0000-0000-0000-0000000009e1', 4, 5, -1, 'Torn packs'),
            ('00000000-0000-0000-0000-0000000009e2', 2, 2, 0, null),
            ('00000000-0000-0000-0000-0000000009e3', 2.5, 3, -0.5, null),
            ('00000000-0000-0000-0000-0000000009e5', 0, 4, -4, null),
            ('00000000-0000-0000-0000-0000000009e6', null, null, null, null) $$,
  'a posted count keeps what it found, however stock moves later');
select isnt((select inventory_txn_id from stock_count_lines
              where stock_count_id = (select id from sc) and product_id = '00000000-0000-0000-0000-0000000009e1'),
            null::uuid, 'each line links to its adjustment');

select throws_ok($$ select post_stock_count((select id from sc), null, null) $$, '22023',
                 (select format('SC-%s is already posted', number) from stock_counts where id = (select id from sc)),
                 'a count is posted once');
select throws_ok($$ select count_stock_scan((select id from sc), '400000000001') $$, '22023',
                 (select format('SC-%s is posted; nothing more can be counted in it', number)
                    from stock_counts where id = (select id from sc)),
                 'and nothing more is counted into it');
select throws_ok($$ insert into inventory_txns (txn_type, product_id, qty, stock_count_id)
                    values ('adjust', '00000000-0000-0000-0000-0000000009e1', 1, (select id from sc)) $$,
                 '42501', null, 'nobody writes an adjustment from a count directly');

-- Cancelling -------------------------------------------------------------------------------------
create temp table sc2 as
select start_stock_count(array['00000000-0000-0000-0000-0000000000d1'::uuid], null, null) as id;
grant select on sc2 to authenticated;
select count_stock_scan((select id from sc2), '400000000001');
select is(cancel_stock_count((select id from sc2)), 'cancelled', 'an admin cancels a count');
select results_eq(
  $$ select status, cancelled_by from stock_counts where id = (select id from sc2) $$,
  $$ values ('cancelled'::text, '00000000-0000-0000-0000-0000000000a2'::uuid) $$, 'it''s marked cancelled, by the admin');
select is((select on_hand from product_stock where product_id = '00000000-0000-0000-0000-0000000009e1'), 4::numeric,
          'and nothing is changed');
select throws_ok($$ select cancel_stock_count((select id from sc2)) $$, '22023',
                 (select format('SC-%s is already cancelled', number) from stock_counts where id = (select id from sc2)),
                 'a cancelled count can''t be cancelled again');

-- Reasons are optional: a count posts with none at all.
create temp table sc3 as
select start_stock_count(array['00000000-0000-0000-0000-0000000000d1'::uuid], array['Wilson'], null) as id;
grant select on sc3 to authenticated;
select set_stock_count_qty((select id from sc3), '00000000-0000-0000-0000-0000000009e1', 6);
select is((post_stock_count((select id from sc3), null, null) ->> 'adjusted')::int, 1,
          'a count posts without any reasons');
select is((select note from inventory_txns where stock_count_id = (select id from sc3)),
          (select 'Stock count SC-' || number from stock_counts where id = (select id from sc3)),
          'and its adjustment just names the count');

select * from finish();
rollback;
