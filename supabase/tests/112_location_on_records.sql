-- Every record knows its store, and stock is kept by store (0153).
begin;
\ir helpers/setup.psql

select plan(18);

-- Every one of these takes the register's store by default.
select is(
  (select array_agg(c.relname::text order by c.relname)
     from pg_attribute a
     join pg_class c on c.oid = a.attrelid
     join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
    where c.relnamespace = 'public'::regnamespace and a.attname = 'location_id' and a.attnotnull
      and pg_get_expr(d.adbin, d.adrelid) = 'current_location_id()'),
  array['day_closes', 'demo_loans', 'drawers', 'gift_card_txns', 'held_tickets', 'import_batches', 'inventory_txns',
        'po_receipts', 'product_units', 'purchase_orders', 'refunds', 'sales', 'stock_counts', 'store_credit_txns',
        'string_jobs'],
  'the records that belong to a store');
select is((select count(*)::int from drawers where location_id <> tests.main_store()), 0,
          'what was there before is in the first store');
-- Each column was added with the first store as a fixed default, so every row
-- already there reads as that store without being rewritten: no update, no
-- trigger, no changed updated_at (6D review). Postgres keeps that value for
-- rows older than the column, and nothing since has rewritten these tables.
-- This reads a Postgres internal: a later migration that rewrites one of these
-- tables (a column type change, VACUUM FULL, CLUSTER) clears the saved value and
-- fails this test without anything being wrong. Then drop that table from the
-- list, or this test, once the rewrite is checked another way.
select is(
  (select array_agg(c.relname::text order by c.relname)
     from pg_attribute a
     join pg_class c on c.oid = a.attrelid
    where c.relnamespace = 'public'::regnamespace and a.attname = 'location_id' and a.attnotnull
      and a.atthasmissing and a.attmissingval::text = '{' || tests.main_store() || '}'),
  array['day_closes', 'demo_loans', 'drawers', 'gift_card_txns', 'held_tickets', 'import_batches', 'inventory_txns',
        'po_receipts', 'product_units', 'purchase_orders', 'refunds', 'sales', 'stock_counts', 'store_credit_txns',
        'string_jobs'],
  'rows from before the stores read as the first store, unchanged');

-- With one store, by store is the same as together --------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select receive_units('00000000-0000-0000-0000-0000000000b2', '["F1", "F2"]');
select is_empty(
  $$ (select product_id, on_hand, is_low from product_stock) except (select product_id, on_hand, is_low from location_stock) $$,
  'one store''s stock is the shop''s stock');
select is((select count(*) from location_stock), (select count(*) from products), 'one row per product');
select is_empty(
  $$ (select product_id, on_hand, committed, available from product_available)
     except (select product_id, on_hand, committed::int, available from location_available) $$,
  'and what''s available is the same');

-- Two stores ------------------------------------------------------------------------------------
select tests.clear_authentication();
select tests.add_eastside();
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select receive_stock('00000000-0000-0000-0000-0000000000b1', 4, null, null, null) $$, '22023',
                 'Choose which store this register is in first', 'stock can''t come in without knowing where');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select receive_stock('00000000-0000-0000-0000-0000000000b1', 4, null, null, null);
select receive_units('00000000-0000-0000-0000-0000000000b2', '["F3"]');
select results_eq(
  $$ select l.name, s.product_id, s.on_hand from location_stock s join locations l on l.id = s.location_id
      where s.product_id in ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b2')
      order by 1, 2 $$,
  $$ values ('Eastside',   '00000000-0000-0000-0000-0000000000b1'::uuid, 4::numeric),
            ('Eastside',   '00000000-0000-0000-0000-0000000000b2'::uuid, 1),
            ('Main store', '00000000-0000-0000-0000-0000000000b1'::uuid, 10),
            ('Main store', '00000000-0000-0000-0000-0000000000b2'::uuid, 2) $$,
  'each store has its own stock, strings and frames');
select is((select on_hand from product_stock where product_id = '00000000-0000-0000-0000-0000000000b1'), 14::numeric,
          'product_stock is every store together');

-- A string job reserves at its own store.
insert into customer_rackets (id, customer_id, model)
values ('00000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000c1', 'Racquet');
insert into string_jobs (customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price)
values ('00000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000b1',
        '00000000-0000-0000-0000-0000000000b1', 50, 50, 30);
select results_eq(
  $$ select l.name, a.committed::int, a.available from location_available a join locations l on l.id = a.location_id
      where a.product_id = '00000000-0000-0000-0000-0000000000b1' order by 1 $$,
  $$ values ('Eastside', 1, 3::numeric), ('Main store', 0, 10) $$, 'strings are reserved at the job''s store');
select is((select committed from product_available where product_id = '00000000-0000-0000-0000-0000000000b1'), 1,
          '…and once for the shop');

-- A frame's history says where it was -----------------------------------------------------------
select results_eq(
  $$ select from_status, to_status, h.location_id from unit_status_changes h join product_units u on u.id = h.product_unit_id
      where u.barcode = 'F3' $$,
  $$ values (null::text, 'in_stock', '00000000-0000-0000-0000-0000000000f2'::uuid) $$, 'received at Eastside');
select tests.clear_authentication();
update product_units set location_id = tests.main_store() where barcode = 'F3';
select is((select count(*)::int from unit_status_changes h join product_units u on u.id = h.product_unit_id
            where u.barcode = 'F3' and h.from_status = 'in_stock' and h.to_status = 'in_stock'
              and h.location_id = tests.main_store()), 1, 'a move between stores is recorded');
update product_units set note = 'x' where barcode = 'F3';
select is((select count(*)::int from unit_status_changes h join product_units u on u.id = h.product_unit_id
            where u.barcode = 'F3'), 2, 'other edits aren''t');

-- A closed store shows only what it still has --------------------------------------------------------
update locations set is_active = false where name = 'Eastside';
select results_eq($$ select product_id, on_hand from location_stock where location_id = '00000000-0000-0000-0000-0000000000f2' $$,
                  $$ values ('00000000-0000-0000-0000-0000000000b1'::uuid, 4::numeric) $$,
                  'a closed store''s leftover stock still shows, and nothing else');

-- Signed out, and not yet approved --------------------------------------------------------------------
select tests.create_staff('00000000-0000-0000-0000-0000000000a9', 'pending@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a9');
select is((select count(*)::int from location_stock), 0, 'an account not approved yet sees no stock by store');
select tests.clear_authentication();
select tests.act_as_anon();
select throws_ok($$ select * from location_stock $$, '42501', null, 'signed-out visitors can''t read it');
select throws_ok($$ select * from location_available $$, '42501', null, 'nor what''s available');

select * from finish();
rollback;
