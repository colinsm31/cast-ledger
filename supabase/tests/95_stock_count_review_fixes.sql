-- Stock counts: code review fixes (0133).
begin;
\ir helpers/setup.psql

select plan(27);

-- Racquets (the serialized test category). The test racquet's frames:
--   F-1 in stock, seen               → found
--   F-2 in stock, not seen           → missing: retired
--   F-3 sold, refunded during count  → new: left alone
--   F-4 in stock, on a held ticket   → held: left alone
--   F-5 retired by an earlier count, seen → back in stock
--   F-6 retired as damaged, seen     → check: stays retired
-- Racquet Two (G-1, G-2): no frame seen → uncounted, left alone.
-- Racquet Three (H-1): no frame seen, counted as 0 → retired.
insert into products (id, category_id, brand, name, sell_price, cost, barcode) values
  ('00000000-0000-0000-0000-0000000009f2', '00000000-0000-0000-0000-0000000000d2', 'TestBrand', 'Racquet Two', 200, 100, null),
  ('00000000-0000-0000-0000-0000000009f3', '00000000-0000-0000-0000-0000000000d2', 'TestBrand', 'Racquet Three', 200, 100, null);
insert into product_units (product_id, barcode, status) values
  ('00000000-0000-0000-0000-0000000000b2', 'F-1', 'in_stock'),
  ('00000000-0000-0000-0000-0000000000b2', 'F-2', 'in_stock'),
  ('00000000-0000-0000-0000-0000000000b2', 'F-3', 'sold'),
  ('00000000-0000-0000-0000-0000000000b2', 'F-4', 'in_stock'),
  ('00000000-0000-0000-0000-0000000000b2', 'F-5', 'in_stock'),
  ('00000000-0000-0000-0000-0000000000b2', 'F-6', 'retired'),
  ('00000000-0000-0000-0000-0000000009f2', 'G-1', 'in_stock'),
  ('00000000-0000-0000-0000-0000000009f2', 'G-2', 'in_stock'),
  ('00000000-0000-0000-0000-0000000009f3', 'H-1', 'in_stock');

-- F-5 was retired by an earlier count.
insert into stock_counts (id, status, cancelled_at) values ('00000000-0000-0000-0000-0000000009c0', 'cancelled', now());
select set_config('acestock.unit_stock_count_id', '00000000-0000-0000-0000-0000000009c0', true);
update product_units set status = 'retired' where barcode = 'F-5';
select set_config('acestock.unit_stock_count_id', '', true);

-- All of that happened an hour ago.
update product_units set created_at = now() - interval '1 hour'
 where product_id in ('00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000009f2',
                      '00000000-0000-0000-0000-0000000009f3');
update unit_status_changes set changed_at = now() - interval '1 hour'
 where product_unit_id in (select id from product_units where barcode ~ '^[FGH]-');

-- Counting the racquets ---------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
create temp table sc as
select start_stock_count(array['00000000-0000-0000-0000-0000000000d2'::uuid], null, null) as id;
grant select on sc to authenticated;

-- It began half an hour ago. Since then F-3 was refunded and F-4 put on a held ticket.
select tests.clear_authentication();
update stock_counts set started_at = now() - interval '30 minutes' where id = (select id from sc);
update product_units set status = 'in_stock' where barcode = 'F-3';
insert into held_tickets (name, ticket, held_by, expires_at)
select 'Racquet on hold', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('productUnitId', id, 'qty', 1))),
       '00000000-0000-0000-0000-0000000000a1', now() + interval '1 day'
  from product_units where barcode = 'F-4';

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select count_stock_scan((select id from sc), code) from unnest(array['F-1', 'F-5', 'F-6']) code;

-- Blind counting ------------------------------------------------------------------------
select throws_ok($$ select * from stock_count_review((select id from sc)) $$, '42501',
                 'Only an admin can see what a count expects while it''s open',
                 'staff can''t see what an open count expects');
select results_eq(
  $$ select barcode from stock_count_frames where stock_count_id = (select id from sc) order by barcode $$,
  $$ values ('F-1'::text), ('F-5'), ('F-6') $$,
  'staff see only the frames they''ve seen');
select is(has_function_privilege('authenticated', 'stock_on_hand_at(uuid, timestamptz, uuid)', 'execute'), false,
          'and can''t work out what was on hand directly');

-- What posting will do ------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select barcode, outcome from stock_count_frames where stock_count_id = (select id from sc) order by barcode $$,
  $$ values ('F-1'::text, 'found'::text), ('F-2', 'missing'), ('F-3', 'new'), ('F-4', 'held'),
            ('F-5', 'back_in_stock'), ('F-6', 'check'), ('G-1', 'uncounted'), ('G-2', 'uncounted'),
            ('H-1', 'uncounted') $$,
  'a refunded frame is new, a held one is held, one retired as damaged is to check, an unseen model is uncounted');
select results_eq(
  $$ select product_id, counted_qty, expected_qty, variance from stock_count_review((select id from sc)) order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000000b2'::uuid, 2::numeric, 2::numeric, 0::numeric),
            ('00000000-0000-0000-0000-0000000009f2', null, 2, null),
            ('00000000-0000-0000-0000-0000000009f3', null, 1, null) $$,
  'a racquet with no frame seen is uncounted, and shows how many frames it has');

-- Posting checks ---------------------------------------------------------------------------
select throws_ok($$ select post_stock_count((select id from sc), array['00000000-0000-0000-0000-0000000000b2'::uuid], null) $$,
                 '22023', 'TestBrand Test Racquet 100 has been counted since, so it can''t be counted as 0. Refresh the review.',
                 'a racquet with a frame seen can''t be counted as 0, and it''s named');
select throws_ok($$ select post_stock_count((select id from sc), null, '{"00000000-0000-0000-0000-0000000009f2": "Gone"}') $$,
                 '22023', 'TestBrand Racquet Two isn''t counted any more, so its reason can''t be kept. Refresh the review.',
                 'a reason for an uncounted product isn''t silently dropped');
select throws_ok($$ select post_stock_count((select id from sc), null, '{"not-a-product": "x"}') $$,
                 '22023', (select format('A reason was given for a product that isn''t in SC-%s', number)
                             from stock_counts where id = (select id from sc)),
                 'a reason key must be a product');

-- Posting ---------------------------------------------------------------------------------
select is(
  post_stock_count((select id from sc), array['00000000-0000-0000-0000-0000000009f3'::uuid, null],
                   '{"00000000-0000-0000-0000-0000000000B2": "Shelf check"}'),
  '{"adjusted": 2, "units_up": 1, "units_down": -2, "frames_retired": 2, "frames_back": 1, "frames_moved": 0}'::jsonb,
  'posts with a racquet counted as 0, a null in the list ignored and a reason key in capitals; offsetting frames still count as adjusted');
select results_eq(
  $$ select barcode, status from product_units where barcode ~ '^[FGH]-' order by barcode $$,
  $$ values ('F-1'::text, 'in_stock'::text), ('F-2', 'retired'), ('F-3', 'in_stock'), ('F-4', 'in_stock'),
            ('F-5', 'in_stock'), ('F-6', 'retired'), ('G-1', 'in_stock'), ('G-2', 'in_stock'), ('H-1', 'retired') $$,
  'only missing frames and the model counted as 0 are retired; refunded, held and uncounted frames are left alone');
select is((select c.reason from unit_status_changes c join product_units u on u.id = c.product_unit_id
            where u.barcode = 'F-2' and c.stock_count_id = (select id from sc)),
          (select 'Not found in stock count SC-' || number || ': Shelf check' from stock_counts where id = (select id from sc)),
          'the reason given in capitals reaches the frame''s history');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select results_eq(
  $$ select product_id, counted_qty, expected_qty from stock_count_review((select id from sc)) order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000000b2'::uuid, 2::numeric, 2::numeric),
            ('00000000-0000-0000-0000-0000000009f2', null, 2),
            ('00000000-0000-0000-0000-0000000009f3', 0, 1) $$,
  'staff see a posted count''s figures');
select results_eq(
  $$ select barcode, outcome from stock_count_frames
      where stock_count_id = (select id from sc) and product_id = '00000000-0000-0000-0000-0000000000b2' order by barcode $$,
  $$ values ('F-1'::text, 'found'::text), ('F-2', 'missing'), ('F-5', 'found'), ('F-6', 'check') $$,
  'a posted count still lists the frames it retired');

-- Counting by quantity ----------------------------------------------------------------------
-- k1 5 on hand, scanned twice with a sale between the scans; k2 3 on hand,
-- typed 3; k3 2 on hand, not counted. Received an hour ago.
select tests.clear_authentication();
insert into products (id, category_id, brand, name, sell_price, cost, barcode) values
  ('00000000-0000-0000-0000-0000000009d1', '00000000-0000-0000-0000-0000000000d1', 'Wilson', 'Grip K1', 10, 4, '400000000951'),
  ('00000000-0000-0000-0000-0000000009d2', '00000000-0000-0000-0000-0000000000d1', 'Wilson', 'Grip K2', 10, 4, null),
  ('00000000-0000-0000-0000-0000000009d3', '00000000-0000-0000-0000-0000000000d1', 'Wilson', 'Grip K3', 10, 4, null);
insert into inventory_txns (txn_type, product_id, qty, created_at) values
  ('receive', '00000000-0000-0000-0000-0000000009d1', 5, now() - interval '1 hour'),
  ('receive', '00000000-0000-0000-0000-0000000009d2', 3, now() - interval '1 hour'),
  ('receive', '00000000-0000-0000-0000-0000000009d3', 2, now() - interval '1 hour');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
create temp table sc2 as
select start_stock_count(array['00000000-0000-0000-0000-0000000000d1'::uuid], null, null) as id;
grant select on sc2 to authenticated;
select count_stock_scan((select id from sc2), '400000000951') from generate_series(1, 2);
select set_stock_count_qty((select id from sc2), '00000000-0000-0000-0000-0000000009d2', 3);
select tests.clear_authentication();
update stock_count_lines set counted_at = now() - interval '10 minutes'
 where stock_count_id = (select id from sc2) and product_id = '00000000-0000-0000-0000-0000000009d1';
insert into inventory_txns (txn_type, product_id, qty, created_at)
values ('sell', '00000000-0000-0000-0000-0000000009d1', -1, now() - interval '5 minutes');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select product_id, counted_qty, expected_qty, moved_during_count from stock_count_review((select id from sc2))
      where product_id in ('00000000-0000-0000-0000-0000000009d1', '00000000-0000-0000-0000-0000000009d2',
                           '00000000-0000-0000-0000-0000000009d3')
      order by product_id $$,
  $$ values ('00000000-0000-0000-0000-0000000009d1'::uuid, 2::numeric, 5::numeric, true),
            ('00000000-0000-0000-0000-0000000009d2', 3, 3, false),
            ('00000000-0000-0000-0000-0000000009d3', null, 2, false) $$,
  'a product sold between its first and last scan is flagged; an uncounted one shows what it has now');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select set_stock_count_qty((select id from sc2), '00000000-0000-0000-0000-0000000009d2', 100000) $$,
                 '22023', 'A count can be at most 99999', 'a count is at most 99999');
select throws_ok($$ select set_stock_count_unit_seen((select id from sc2), gen_random_uuid(), true) $$,
                 '22023', 'Unknown frame', 'an unknown frame is refused');
select throws_ok($$ select set_stock_count_qty((select id from sc2), gen_random_uuid(), 1) $$,
                 '22023', 'Unknown product', 'an unknown product is refused');

-- Accounts without staff access ---------------------------------------------------------------
select tests.clear_authentication();
select tests.create_staff('00000000-0000-0000-0000-0000000000a3', 'pending@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a3');
select throws_ok($$ select count_stock_scan((select id from sc2), '400000000951') $$, '42501', null,
                 'a pending account can''t scan');
select throws_ok($$ select set_stock_count_qty((select id from sc2), '00000000-0000-0000-0000-0000000009d2', 1) $$,
                 '42501', null, 'or type a number');
select throws_ok($$ select set_stock_count_unit_seen((select id from sc2), (select id from product_units where barcode = 'F-1'), true) $$,
                 '42501', null, 'or tick a frame');
select throws_ok($$ select * from stock_count_review((select id from sc2)) $$, '42501', null,
                 'or see the review');
select throws_ok($$ select post_stock_count((select id from sc2), null, null) $$, '42501', null,
                 'or post');
select is((select count(*)::int from stock_count_frames), 0, 'and sees no frames');

-- A closed count refuses scans with its own code -------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select cancel_stock_count((select id from sc2));
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select count_stock_scan((select id from sc2), '400000000951') $$, '55000',
                 (select format('SC-%s is cancelled; nothing more can be counted in it', number)
                    from stock_counts where id = (select id from sc2)),
                 'a cancelled count refuses scans with 55000, so a register knows to reload');
select throws_ok($$ select set_stock_count_qty((select id from sc2), '00000000-0000-0000-0000-0000000009d2', 1) $$,
                 '55000', null, 'and typed numbers');
select is((select counted_qty from stock_count_lines where stock_count_id = (select id from sc2)
            and product_id = '00000000-0000-0000-0000-0000000009d2'), 3::numeric, 'which change nothing');
select is((select count(*)::int from stock_count_review((select id from sc2))), 3,
          'staff see a cancelled count''s lines');

select * from finish();
rollback;
