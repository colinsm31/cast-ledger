-- Phase 4B fixes from the 4C review (0128): a return after a string change's
-- give-back, and which days End of Day lists as still open.
begin;
\ir helpers/setup.psql

select plan(5);

-- A $48 job: a $30 string + $18 labour, then changed to a $20 string ($10 back).
update settings set stringing_labor = 18, tax_stringing = false, time_zone = 'America/Chicago' where id;
insert into products (id, category_id, brand, name, sell_price, attributes)
select '00000000-0000-0000-0000-0000000000b5', id, 'TestBrand', 'Thirty', 30, '{"color":"Red","gauge":"16"}'
  from categories where name = 'Strings';
insert into inventory_txns (txn_type, product_id, qty) values ('receive', '00000000-0000-0000-0000-0000000000b5', 10);
insert into customer_rackets (id, customer_id, model) values
  ('00000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000c1', 'Down');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price)
values ('00000000-0000-0000-0000-000000000f02', '00000000-0000-0000-0000-0000000000f2',
        '00000000-0000-0000-0000-0000000000b5', '00000000-0000-0000-0000-0000000000b5', 55, 53, 48);
create temp table s as
select record_sale('[{"string_job_id":"00000000-0000-0000-0000-000000000f02","qty":1,"unit_price":48}]',
                   '00000000-0000-0000-0000-0000000000c1', '[{"method":"credit","amount":48}]', null) as id;
select change_paid_string_job('00000000-0000-0000-0000-000000000f02', '00000000-0000-0000-0000-0000000000b1',
       '00000000-0000-0000-0000-0000000000b1', 55, 53, '[{"method":"credit","amount":10}]');

-- Then the whole job is returned: the $38 still paid comes back.
select lives_ok(
  $$ select record_refund((select id from s),
       jsonb_build_array(jsonb_build_object('sale_line_id',
         (select id from sale_lines where sale_id = (select id from s) and kind = 'charge'), 'qty', 1)),
       '[{"method":"credit","amount":38}]', 'return', null) $$,
  'the job is returned after its give-back');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select revenue, refunds, strings_revenue, labor_revenue, net_revenue
       from report_stringing_summary(now() - interval '1 hour', now() + interval '1 hour') $$,
  $$ values (48.00::numeric, 48.00::numeric, 0.00::numeric, 0.00::numeric, 0.00::numeric) $$,
  'charged $48, all given back: nothing left in strings or labour');

-- Days still open -----------------------------------------------------------------------
select tests.clear_authentication();
create function tests.at(p_day date, p_time time) returns timestamptz language sql as $$
  select (p_day + p_time) at time zone 'America/Chicago' $$;
-- Sales ten and three days ago; End of Day first used five days ago.
insert into sales (sold_at, subtotal, tax, tax_rate, payment_method) values
  (tests.at(shop_day(now()) - 10, '12:00'), 20, 1.65, 8.25, 'credit'),
  (tests.at(shop_day(now()) - 3, '12:00'), 20, 1.65, 8.25, 'credit');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select results_eq($$ select * from unclosed_days() $$, $$ values (shop_day(now())) $$,
                  'before End of Day is ever used, only today is listed');

select tests.clear_authentication();
insert into drawer_sessions (drawer_id, business_day, opened_at, float_counts, float_amount,
                             closed_at, counted_counts, counted_cash)
select id, shop_day(now()) - 5, tests.at(shop_day(now()) - 5, '09:00'), '{}', 0,
       tests.at(shop_day(now()) - 5, '18:00'), '{}', 0
  from drawers order by created_at limit 1;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select results_eq($$ select * from unclosed_days() $$,
                  $$ values (shop_day(now()) - 5), (shop_day(now()) - 3), (shop_day(now())) $$,
                  'the list starts at the first drawer: the sale ten days ago isn''t listed');
select hasnt_function('public', 'fill_sale_line_strings_split', 'the one-time backfill is gone');

select * from finish();
rollback;
