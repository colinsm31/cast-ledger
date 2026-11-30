-- Fixes from the second 4C review (0129).
begin;
\ir helpers/setup.psql

select plan(11);

insert into vendors (id, name, email) values ('00000000-0000-0000-0000-0000000007e1', 'String House', 'orders@stringhouse.test');

-- A barcode already on a unit is named when receiving ------------------------------
select receive_units('00000000-0000-0000-0000-0000000000b2', '["RQ-OLD"]');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table po as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":2,"unit_cost":140}]', null) as id;
select set_purchase_order_status((select id from po), 'send');
select throws_ok(
  $$ select receive_purchase_order((select id from po),
       jsonb_build_array(jsonb_build_object('po_line_id', (select id from po_lines), 'barcodes', '["RQ-OLD"]'::jsonb)), null) $$,
  'P0001', 'Barcode RQ-OLD is already the barcode of a TestBrand Test Racquet 100 unit',
  'a barcode already on a unit is named, not a raw duplicate error (the barcode guard, 0134)');
select ok((select prosrc ~ 'from products[^;]*\sfor no key update;' and prosrc !~ 'from products[^;]*\sfor update;'
             from pg_proc where proname = 'receive_purchase_order'),
          'receiving locks its products "for no key update" (race 28 shows a sale isn''t held up)');

-- The 5-an-hour email cap counts first sends and resends --------------------------------
create temp table m as select queue_purchase_order_email((select id from po), 'orders@stringhouse.test') as id;
select tests.clear_authentication();
select is(purchase_order_emails_last_hour((select id from po)), 1, 'a first send counts once');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.clear_authentication();
update notifications set status = 'failed', finished_at = now() where id = (select id from m);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select resend_notification((select id from m));
select tests.clear_authentication();
update notifications set status = 'failed', finished_at = now() where id = (select id from m);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select resend_notification((select id from m));
select tests.clear_authentication();
select is(purchase_order_emails_last_hour((select id from po)), 3, 'each Send again counts too, even while it waits in the queue');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select queue_purchase_order_email((select id from po), 'orders@stringhouse.test');
select queue_purchase_order_email((select id from po), 'orders@stringhouse.test');
select throws_ok($$ select queue_purchase_order_email((select id from po), 'orders@stringhouse.test') $$, '22023',
                 'PO-' || (select number from purchase_orders) || ' was already emailed 5 times in the last hour; try again later',
                 'the sixth email in an hour is refused, resends included');
select tests.clear_authentication();
update notifications set send_times = array[now() - interval '2 hours'] where id = (select id from m);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.clear_authentication();
select is(purchase_order_emails_last_hour((select id from po)), 2, 'sends more than an hour ago no longer count');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');

-- Tracking switch: only open orders or received lines count ---------------------------------
select tests.clear_authentication();
insert into products (id, category_id, name) values
  ('00000000-0000-0000-0000-0000000000b6', '00000000-0000-0000-0000-0000000000d1', 'Grip On Order');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table po2 as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b6","qty":3}]', null) as id;
select tests.clear_authentication();
select throws_like($$ update products set category_id = '00000000-0000-0000-0000-0000000000d2'
                     where id = '00000000-0000-0000-0000-0000000000b6' $$,
                   '%has stock history%', 'a product on an open order can''t switch tracking');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select set_purchase_order_status((select id from po2), 'cancel');
select tests.clear_authentication();
select lives_ok($$ update products set category_id = '00000000-0000-0000-0000-0000000000d2'
                    where id = '00000000-0000-0000-0000-0000000000b6' $$,
                'once its only order is cancelled, it can');

-- Stringing report: a give-back after a refund doesn't change the refund's split ---------------
update settings set stringing_labor = 18, tax_stringing = false where id;
insert into customer_rackets (id, customer_id, model) values
  ('00000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000c1', 'Frame');
insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price)
values ('00000000-0000-0000-0000-000000000f02', '00000000-0000-0000-0000-0000000000f2',
        '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 55, 53, 48);
insert into sales (id, sold_at, subtotal) values ('00000000-0000-0000-0000-0000000005b1', '2026-10-01 15:00Z', 48);
insert into sale_lines (id, sale_id, string_job_id, qty, unit_price) values
  ('00000000-0000-0000-0000-0000000005c1', '00000000-0000-0000-0000-0000000005b1',
   '00000000-0000-0000-0000-000000000f02', 1, 48);
-- The insert trigger works the split out from the job; this one is $30 strings + $18 labour.
update sale_lines set strings_amount = 30, labor_amount = 18 where id = '00000000-0000-0000-0000-0000000005c1';
-- A $38 refund on Oct 5, then (oddly) a $10 string-change give-back on Oct 20.
insert into refunds (id, sale_id, refunded_at) values
  ('00000000-0000-0000-0000-0000000005d1', '00000000-0000-0000-0000-0000000005b1', '2026-10-05 15:00Z'),
  ('00000000-0000-0000-0000-0000000005d2', '00000000-0000-0000-0000-0000000005b1', '2026-10-20 15:00Z');
insert into refund_lines (refund_id, sale_line_id, qty, unit_price, kind) values
  ('00000000-0000-0000-0000-0000000005d1', '00000000-0000-0000-0000-0000000005c1', 1, 38, 'return'),
  ('00000000-0000-0000-0000-0000000005d2', '00000000-0000-0000-0000-0000000005c1', 1, 10, 'string_change');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select refunds, strings_revenue, labor_revenue from report_stringing_summary('2026-10-04Z', '2026-10-06Z') $$,
  $$ values (38.00::numeric, -23.75::numeric, -14.25::numeric) $$,
  'a refund splits by the line as it stood then; a later give-back doesn''t change it');
select results_eq(
  $$ select refunds, strings_revenue, labor_revenue from report_stringing_summary('2026-10-19Z', '2026-10-21Z') $$,
  $$ values (10.00::numeric, -6.25::numeric, -3.75::numeric) $$,
  'the later give-back takes back only the strings left on the line, the rest labour (0134)');
select results_eq(
  $$ select refunds, strings_revenue, labor_revenue from report_stringing_summary('2026-09-01Z', '2026-11-01Z') $$,
  $$ values (48.00::numeric, 0.00::numeric, 0.00::numeric) $$,
  'over all time, a line refunded in full gives back exactly its strings and labour');

select * from finish();
rollback;
