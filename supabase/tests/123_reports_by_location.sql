-- Reports for one store or every store together (0164).
begin;
\ir helpers/setup.psql
\ir helpers/report_sales.psql

select plan(15);

create function tests.eastside() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000f2'::uuid $$;
grant execute on all functions in schema tests to authenticated;

-- The report sales are at Main. Then Eastside opens: S2 (the stringing job
-- and gift card) was rung there, its job is there, and R1 (S1's string back)
-- was given there. Each store lends a demo; Main sends 2 strings to Eastside.
insert into product_units (id, product_id, barcode, status) values
  ('00000000-0000-0000-0000-000000000ad1', '00000000-0000-0000-0000-0000000000b2', 'DEMO-M', 'demo');
insert into demo_loans (product_unit_id, customer_id, out_at, due_back_at) values
  ('00000000-0000-0000-0000-000000000ad1', '00000000-0000-0000-0000-0000000000c1', '2026-11-02 10:00Z', '2026-11-05 10:00Z');
select tests.add_eastside();
update sales set location_id = tests.eastside() where id = '00000000-0000-0000-0000-0000000005c2';
update refunds set location_id = tests.eastside() where id = '00000000-0000-0000-0000-0000000008c1';
update string_jobs set location_id = tests.eastside(), entered_at = '2026-11-11 10:00Z'
 where id = '00000000-0000-0000-0000-0000000000e1';
insert into product_units (id, product_id, barcode, status, location_id) values
  ('00000000-0000-0000-0000-000000000ad2', '00000000-0000-0000-0000-0000000000b2', 'DEMO-E', 'demo', tests.eastside());
insert into demo_loans (product_unit_id, customer_id, out_at, due_back_at, location_id) values
  ('00000000-0000-0000-0000-000000000ad2', '00000000-0000-0000-0000-0000000000c1', '2026-11-03 10:00Z', '2026-11-06 10:00Z',
   tests.eastside());
insert into inventory_txns (txn_type, product_id, qty, location_id)
values ('receive', '00000000-0000-0000-0000-0000000000b1', 3, tests.eastside());
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
select send_stock_transfer(save_stock_transfer(null, tests.eastside(),
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":2}]', '[]'));

-- Still admin-only, for a store too
select throws_ok($$ select * from report_sales_by('2026-11-01Z', '2026-12-01Z', 'store', tests.eastside()) $$,
                 '42501', 'Only an admin can see reports', 'staff can''t see a store''s report');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');

-- Sales ------------------------------------------------------------------------------------------
select results_eq(
  $$ select label, sales, returns, net_sales from report_sales_by('2026-11-01Z', '2026-12-01Z', 'store') $$,
  $$ values ('Main store'::text, 50.00::numeric, 0::numeric, 50.00::numeric),
            ('Eastside', 30.00, 20.00, 10.00) $$,
  'by store: a refund counts at the store it was given at');
select results_eq(
  $$ select label, sales, returns from report_sales_by('2026-11-01Z', '2026-12-01Z', 'category', tests.eastside()) $$,
  $$ values ('Stringing'::text, 30.00::numeric, 0::numeric), ('Strings', 0, 20.00) $$,
  'Eastside''s sales by category: its stringing and the string it took back');
select results_eq(
  $$ select label, net_qty, net_sales, cost from report_sales_by('2026-11-01Z', '2026-12-01Z', 'product') $$,
  $$ select label, sum(net_qty)::int, sum(net_sales), sum(cost)
       from (select * from report_sales_by('2026-11-01Z', '2026-12-01Z', 'product', tests.main_store())
             union all
             select * from report_sales_by('2026-11-01Z', '2026-12-01Z', 'product', tests.eastside())) x
      group by label order by sum(net_sales) desc, label $$,
  'the stores'' sales by product add up to every store''s');
select throws_ok($$ select * from report_sales_by('2026-11-01Z', '2026-12-01Z', 'colour') $$, '22023',
                 'A sales report is by category, brand, product, staff or store, not colour', 'an unknown grouping is refused');

-- Price changes ----------------------------------------------------------------------------------
select is((select count(*) from report_price_changes('2026-11-01Z', '2026-12-01Z', tests.main_store()))::int, 2,
          'Main''s price changes: S1''s new price and discount');
select is((select count(*) from report_price_changes('2026-11-01Z', '2026-12-01Z', tests.eastside()))::int, 0,
          'Eastside made none');
select is((select count(*) from report_price_changes('2026-11-01Z', '2026-12-01Z'))::int, 2, 'every store: the same two');

-- Stringing --------------------------------------------------------------------------------------
select results_eq(
  $$ select jobs_entered, revenue, refunds from report_stringing_summary('2026-11-01Z', '2026-12-01Z', tests.eastside()) $$,
  $$ values (1, 30.00::numeric, 0::numeric) $$, 'Eastside''s stringing: its job and its money');
select results_eq(
  $$ select jobs_entered, revenue from report_stringing_summary('2026-11-01Z', '2026-12-01Z', tests.main_store()) $$,
  $$ values (0, 0::numeric) $$, 'none at Main');

-- Demos ------------------------------------------------------------------------------------------
select results_eq(
  $$ select loans, out_now from report_demos('2026-11-01Z', '2026-12-01Z', tests.eastside()) $$,
  $$ values (1, 1) $$, 'Eastside''s demo report: its own loan');
select results_eq(
  $$ select loans, out_now from report_demos('2026-11-01Z', '2026-12-01Z') $$,
  $$ values (2, 2) $$, 'every store: both loans');

-- Inventory value: Main has 8 strings (2 sent), Eastside 3 with 2 on the way ------------------------
select results_eq(
  $$ select trim_scale(on_hand), trim_scale(on_the_way), on_the_way_value_at_cost
       from report_inventory_value(tests.eastside()) where product_id = '00000000-0000-0000-0000-0000000000b1' $$,
  $$ values (3::numeric, 2::numeric, 16.00::numeric) $$, 'Eastside''s strings, and the 2 on their way to it');
select results_eq(
  $$ select trim_scale(on_hand), trim_scale(on_the_way), demo_frames
       from report_inventory_value() where product_id in ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b2')
      order by product_id $$,
  $$ values (11::numeric, 2::numeric, 0), (0, 0, 2) $$,
  'every store: 8 + 3 strings with 2 on the way, and both demo frames');

-- QuickBooks summary -----------------------------------------------------------------------------
select results_eq(
  $$ select day, account, memo, debit, credit from report_daily_summary('2026-11-01Z', '2026-12-01Z', 'UTC') order by 1, 2, 3 $$,
  $$ select day, account, memo, sum(amount) filter (where amount > 0), -sum(amount) filter (where amount < 0)
       from (select day, account, memo, coalesce(debit, 0) - coalesce(credit, 0) as amount
               from (select * from report_daily_summary('2026-11-01Z', '2026-12-01Z', 'UTC', tests.main_store())
                     union all
                     select * from report_daily_summary('2026-11-01Z', '2026-12-01Z', 'UTC', tests.eastside())) x) y
      group by day, account, memo having sum(amount) <> 0 order by 1, 2, 3 $$,
  'the stores'' QuickBooks lines add up to every store''s');

select * from finish();
rollback;
