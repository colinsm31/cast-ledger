-- Reorder suggestions: low stock, grouped by vendor, with recent sales (0122).
begin;
\ir helpers/setup.psql

select plan(10);

insert into vendors (id, name) values ('00000000-0000-0000-0000-0000000007e1', 'Racquet Supply Co');
-- The string: 10 on hand, reorder at 12, usually from Racquet Supply Co.
update products set reorder_point = 12, vendor_id = '00000000-0000-0000-0000-0000000007e1', vendor_sku = 'RS-16'
 where id = '00000000-0000-0000-0000-0000000000b1';
-- The racquet: none on hand, reorder at 2, no vendor yet.
update products set reorder_point = 2 where id = '00000000-0000-0000-0000-0000000000b2';
-- A product with plenty in stock isn't suggested.
insert into products (id, category_id, name, reorder_point) values
  ('00000000-0000-0000-0000-0000000000b3', '00000000-0000-0000-0000-0000000000d1', 'Overgrip', 1);
insert into inventory_txns (txn_type, product_id, qty) values ('receive', '00000000-0000-0000-0000-0000000000b3', 20);

-- Sales of the string (as rows only, so stock stays at 10): 5 three days ago,
-- 1 of them since returned, and 4 ten weeks ago (outside an 8-week window).
insert into sales (id, sold_at, subtotal) values
  ('00000000-0000-0000-0000-0000000005b1', now() - interval '3 days', 100),
  ('00000000-0000-0000-0000-0000000005b2', now() - interval '10 weeks', 80);
insert into sale_lines (id, sale_id, product_id, qty, unit_price) values
  ('00000000-0000-0000-0000-0000000005c1', '00000000-0000-0000-0000-0000000005b1', '00000000-0000-0000-0000-0000000000b1', 5, 20),
  ('00000000-0000-0000-0000-0000000005c2', '00000000-0000-0000-0000-0000000005b2', '00000000-0000-0000-0000-0000000000b1', 4, 20);
insert into refunds (id, sale_id) values ('00000000-0000-0000-0000-0000000005d1', '00000000-0000-0000-0000-0000000005b1');
insert into refund_lines (refund_id, sale_line_id, qty, unit_price) values
  ('00000000-0000-0000-0000-0000000005d1', '00000000-0000-0000-0000-0000000005c1', 1, 20);

-- 6 strings already on a draft order.
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null);

select results_eq(
  $$ select product, vendor, vendor_sku, reorder_point, on_hand, available, on_order, sold, suggested_qty
       from report_reorder_suggestions(8, 'America/Chicago')
      where product_id in ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b2',
                           '00000000-0000-0000-0000-0000000000b3') $$,
  $$ values ('TestBrand Test String 16'::text, 'Racquet Supply Co'::text, 'RS-16'::text, 12, 10::numeric, 10::numeric,
             6.000::numeric, 4::numeric, 0::numeric),
            ('TestBrand Test Racquet 100', null, null, 2, 0, 0, 0, 0, 2) $$,
  'low items, by vendor (no vendor last): on hand, on order, sold less returns, and what to order');

select is((select sold from report_reorder_suggestions(12, 'America/Chicago')
            where product_id = '00000000-0000-0000-0000-0000000000b1'),
          8::numeric, 'a longer window counts the older sale too');
select is((select suggested_qty from report_reorder_suggestions(12, 'America/Chicago')
            where product_id = '00000000-0000-0000-0000-0000000000b1'),
          4::numeric, 'the suggestion covers the reorder point plus the weeks'' sales, less available and on order');

-- String promised to an open job counts against what's available.
select tests.clear_authentication();
update products set reorder_point = 9 where id = '00000000-0000-0000-0000-0000000000b1';
insert into customer_rackets (id, customer_id, model) values
  ('00000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000c1', 'Frame');
insert into string_jobs (customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price)
values ('00000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000b1',
        '00000000-0000-0000-0000-0000000000b1', 52, 52, 20);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select on_hand, available from report_reorder_suggestions(8, 'America/Chicago')
      where product_id = '00000000-0000-0000-0000-0000000000b1' $$,
  $$ values (10::numeric, 9::numeric) $$,
  'an item is low when what''s available (less string promised to jobs) is at the reorder point');

-- Cancelled orders don't count as on order.
select set_purchase_order_status((select id from purchase_orders), 'cancel');
select is((select on_order from report_reorder_suggestions(8, 'America/Chicago')
            where product_id = '00000000-0000-0000-0000-0000000000b1'),
          0::numeric, 'a cancelled order isn''t on order');

-- Inactive products aren't suggested.
select tests.clear_authentication();
update products set is_active = false where id = '00000000-0000-0000-0000-0000000000b2';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is((select count(*)::int from report_reorder_suggestions(8, 'America/Chicago')
            where product_id = '00000000-0000-0000-0000-0000000000b2'), 0, 'inactive products aren''t suggested');

-- Checks --------------------------------------------------------------------------
select throws_ok($$ select * from report_reorder_suggestions(0, 'America/Chicago') $$, '22023',
                 'Choose between 1 and 52 weeks of sales', 'the window is 1 to 52 weeks');
select throws_ok($$ select * from report_reorder_suggestions(8, 'Mars/Olympus') $$, '22023',
                 'Unknown time zone: Mars/Olympus', 'an unknown time zone is refused');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select * from report_reorder_suggestions(8, 'America/Chicago') $$, '42501', null,
                 'staff don''t see reorder suggestions');
select is(
  (select prosecdef from pg_proc where proname = 'report_reorder_suggestions'), false,
  'it runs with the caller''s rights, like the other reports');

select * from finish();
rollback;
